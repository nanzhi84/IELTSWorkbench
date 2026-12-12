import Darwin
import Foundation
import SQLite3

public enum DatabaseError: Error, LocalizedError, Sendable {
    case openFailed(path: String, message: String, extendedCode: Int32 = 0)
    case prepareFailed(sql: String, message: String, extendedCode: Int32 = 0)
    case executionFailed(sql: String, message: String, extendedCode: Int32 = 0)
    case invalidData(String), readOnlyDatabase

    public var sqliteExtendedCode: Int32? {
        switch self {
        case .openFailed(_, _, let code), .prepareFailed(_, _, let code), .executionFailed(_, _, let code): return code != 0 ? code : nil
        case .invalidData, .readOnlyDatabase: return nil
        }
    }

    public var errorDescription: String? {
        func tag(_ c: Int32) -> String { c != 0 ? " [sqlite=\(c)]" : "" }
        switch self {
        case .openFailed(let p, let m, let c): return "Failed to open SQLite database at \(p)\(tag(c)): \(m)"
        case .prepareFailed(let s, let m, let c): return "SQLite prepare failed\(tag(c)) (\(m)): \(s)"
        case .executionFailed(let s, let m, let c): return "SQLite execution failed\(tag(c)) (\(m)): \(s)"
        case .invalidData(let reason): return "Invalid database data: \(reason)"
        case .readOnlyDatabase: return "Database is opened in read-only mode; write operations are forbidden."
        }
    }
}

public struct WorkbenchRefreshBundle: Sendable {
    public let snapshot: DashboardSnapshot, changeToken: String, mutationEpoch: UInt64
}

public struct ObjectiveLogReviewBundle: Sendable {
    public let logId: Int64, items: [QuestionItem], materials: [PracticeMaterial], recoveredGroups: RecoveredQuestionGroupBundle
}

public struct CaptureRichnessScore: Comparable, Equatable, Hashable, Sendable {
    public let partCount: Int, tier: Int, itemCount: Int, cachedMediaCount: Int, detailScore: Int

    public static func < (lhs: CaptureRichnessScore, rhs: CaptureRichnessScore) -> Bool {
        (lhs.partCount, lhs.tier, lhs.itemCount, lhs.detailScore, lhs.cachedMediaCount)
            < (rhs.partCount, rhs.tier, rhs.itemCount, rhs.detailScore, rhs.cachedMediaCount)
    }

    internal struct ObjectiveAccumulator {
        let skill: Skill?, validRange: ClosedRange<Int>
        var blockCount = 0, groupCount = 0, extraAudioCount = 0, imageCount = 0, cachedMediaCount = 0
        var hasUncachedMedia = false, hasAnyRow = false
        var audioParts = Set<Int>(), materialParts = Set<Int>()
        var partState: [Int: (hasBlocks: Bool, hasAudio: Bool)] = [:]
        var audioCount: Int { audioParts.count + extraAudioCount }

        init(skill: Skill?) { self.skill = skill; self.validRange = (skill == .reading) ? 1...3 : 1...4 }

        mutating func addMaterial(
            part: Int, blocks: Int, groups: Int, audioUrl: String, audioLocal: String, isCached: (String) -> Bool
        ) {
            hasAnyRow = true
            if validRange.contains(part) { materialParts.insert(part) }
            blockCount += blocks; groupCount += groups
            let hasAudio = !audioUrl.isEmpty || !audioLocal.isEmpty
            if hasAudio {
                if skill == .listening && validRange.contains(part) { audioParts.insert(part) } else { extraAudioCount += 1 }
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
            let covered = expectedParts.union(materialParts)
            let partCount = !covered.isEmpty ? covered.count : ((itemCount > 0 || hasAnyRow) ? 1 : 0)
            let hasMaterials = blockCount > 0 || groupCount > 0, hasMedia = audioCount > 0 || imageCount > 0
            let rawTier = (hasMaterials && hasMedia) ? 3 : ((hasMaterials || hasMedia) ? 2 : (itemCount == 0 ? 0 : 1))
            let score = CaptureRichnessScore(
                partCount: partCount, tier: incomplete ? min(rawTier, 2) : rawTier, itemCount: itemCount,
                cachedMediaCount: cachedMediaCount, detailScore: itemCount + blockCount * 4 + groupCount * 8 + (audioCount + imageCount) * 20
            )
            return (score, hasUncachedMedia || incomplete, incomplete)
        }
    }

    public static func evaluate(_ draft: CaptureDraft, attachmentStore: AttachmentStore? = nil) -> CaptureRichnessScore {
        let isCached: (String) -> Bool = { DataDomainUtil.isLocalCachedPath($0, in: attachmentStore) }
        switch draft {
        case .objectiveTest(let o):
            var acc = ObjectiveAccumulator(skill: o.skill)
            let itemParts = Set(o.items.map(\.part).filter { acc.validRange.contains($0) })
            for m in o.materials {
                acc.addMaterial(
                    part: m.part, blocks: m.contentBlocks.count, groups: m.questionGroups.count,
                    audioUrl: m.audioUrl.trimmed, audioLocal: m.audioLocalPath.trimmed, isCached: isCached
                )
                for g in m.questionGroups { acc.addGroupImages(urls: g.imageUrls, locals: g.imageLocalPaths, isCached: isCached) }
            }
            return acc.finalize(itemCount: o.items.count, expectedParts: itemParts).score
        case .writing(let w):
            let remoteUrls = LenientJSON.dedupTrimmedStrings([w.imageUrl] + w.extraImageUrls)
            let localPaths = LenientJSON.dedupTrimmedStrings([w.imagePath] + w.extraImagePaths)
            return Self.writingScore(
                hasPrompt: !w.promptText.trimmed.isEmpty, hasEssay: !w.essayText.trimmed.isEmpty,
                wordCount: max(0, w.wordCount), imageCount: max(remoteUrls.count, localPaths.count),
                cachedMediaCount: localPaths.filter(isCached).count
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
        var distinctParts = Set<Int>(), turnCount = 0, recorded = 0, qAudio = 0, prompts = 0, cached = 0, hasUncached = false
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
            trackAudio(f.qUrl, f.qLocal, count: &qAudio); trackAudio(f.uUrl, f.uLocal, count: &recorded)
        }
        let partCount = !distinctParts.isEmpty ? distinctParts.count : (turnCount == 0 ? 0 : 1)
        let tier = (recorded > 0 && qAudio > 0 && prompts > 0) ? 3 : ((recorded > 0 && prompts > 0) ? 2 : (turnCount > 0 ? 1 : 0))
        return (CaptureRichnessScore(
            partCount: partCount, tier: tier, itemCount: turnCount, cachedMediaCount: cached,
            detailScore: turnCount * 10 + recorded * 40 + qAudio * 20 + prompts * 5
        ), hasUncached)
    }

    internal static func writingScore(
        hasPrompt: Bool, hasEssay: Bool, wordCount: Int, imageCount: Int, cachedMediaCount: Int
    ) -> CaptureRichnessScore {
        let clampedWords = max(0, wordCount)
        let tier = (hasPrompt && hasEssay && imageCount > 0) ? 3 : ((hasPrompt && hasEssay) ? 2 : ((hasPrompt || hasEssay) ? 1 : 0))
        return CaptureRichnessScore(
            partCount: (hasPrompt || hasEssay || imageCount > 0 || clampedWords > 0) ? 1 : 0, tier: tier,
            itemCount: clampedWords, cachedMediaCount: cachedMediaCount,
            detailScore: clampedWords + imageCount * 50 + (hasPrompt ? 20 : 0)
        )
    }
}

public enum PersistedCaptureMatchKind: String, Equatable, Sendable {
    case exactFingerprint = "exact_fingerprint", authoritativeAlias = "authoritative_alias"
    case canonicalKey = "canonical_key", archivedAttempt = "archived_attempt"
    case objectiveContentFallback = "objective_content_fallback", writingContentFallback = "writing_content_fallback"
    case speakingAudioFallback = "speaking_audio_fallback"
}

public struct PersistedCaptureRichness: Equatable, Sendable {
    public let tier: Int, detailScore: Int, essayNormalizedText: String?, hasUncachedMedia: Bool
    public let partCount: Int, itemCount: Int, cachedMediaCount: Int, hasIncompletePartMaterials: Bool
    public let speakingTurnStamps: [String: PersistedSpeakingTurnStamp]?, dedupMatchKind: PersistedCaptureMatchKind
    public let matchedRecordId: Int64?, matchedFingerprint: String?, speakingFallbackNeedsCacheBackfill: Bool
    public let isArchivedMatch: Bool, attemptStatus: AttemptStatus, isGradedOrReviewed: Bool
    public let canonicalTestKey: String, canonicalUnitKey: String, coveredParts: Set<Int>

    public var isIncomplete: Bool { hasUncachedMedia || hasIncompletePartMaterials }
    public var richnessScore: CaptureRichnessScore {
        CaptureRichnessScore(partCount: partCount, tier: tier, itemCount: itemCount, cachedMediaCount: cachedMediaCount, detailScore: detailScore)
    }

    public init(
        tier: Int, detailScore: Int, essayNormalizedText: String? = nil, hasUncachedMedia: Bool = false,
        partCount: Int = 0, itemCount: Int = 0, cachedMediaCount: Int = 0, hasIncompletePartMaterials: Bool = false,
        speakingTurnStamps: [String: PersistedSpeakingTurnStamp]? = nil, dedupMatchKind: PersistedCaptureMatchKind = .exactFingerprint,
        matchedRecordId: Int64? = nil, matchedFingerprint: String? = nil, speakingFallbackNeedsCacheBackfill: Bool = false,
        isArchivedMatch: Bool = false, attemptStatus: AttemptStatus = .active, isGradedOrReviewed: Bool = false,
        canonicalTestKey: String = "", canonicalUnitKey: String = "", coveredParts: Set<Int> = []
    ) {
        self.tier = tier; self.detailScore = detailScore; self.essayNormalizedText = essayNormalizedText
        self.hasUncachedMedia = hasUncachedMedia; self.partCount = partCount; self.itemCount = itemCount
        self.cachedMediaCount = cachedMediaCount; self.hasIncompletePartMaterials = hasIncompletePartMaterials
        self.speakingTurnStamps = speakingTurnStamps; self.dedupMatchKind = dedupMatchKind
        self.matchedRecordId = matchedRecordId; self.matchedFingerprint = matchedFingerprint
        self.speakingFallbackNeedsCacheBackfill = speakingFallbackNeedsCacheBackfill
        self.isArchivedMatch = isArchivedMatch || attemptStatus == .archived
        self.attemptStatus = self.isArchivedMatch ? .archived : attemptStatus
        self.isGradedOrReviewed = isGradedOrReviewed
        self.canonicalTestKey = canonicalTestKey; self.canonicalUnitKey = canonicalUnitKey
        self.coveredParts = coveredParts
    }

    internal init(
        score: CaptureRichnessScore, essayNormalizedText: String? = nil, hasUncachedMedia: Bool = false,
        hasIncompletePartMaterials: Bool = false, speakingTurnStamps: [String: PersistedSpeakingTurnStamp]? = nil,
        dedupMatchKind: PersistedCaptureMatchKind = .exactFingerprint,
        matchedRecordId: Int64? = nil, matchedFingerprint: String? = nil, speakingFallbackNeedsCacheBackfill: Bool = false,
        isArchivedMatch: Bool = false, attemptStatus: AttemptStatus = .active, isGradedOrReviewed: Bool = false,
        canonicalTestKey: String = "", canonicalUnitKey: String = "", coveredParts: Set<Int> = []
    ) {
        self.init(
            tier: score.tier, detailScore: score.detailScore, essayNormalizedText: essayNormalizedText,
            hasUncachedMedia: hasUncachedMedia, partCount: score.partCount, itemCount: score.itemCount,
            cachedMediaCount: score.cachedMediaCount, hasIncompletePartMaterials: hasIncompletePartMaterials,
            speakingTurnStamps: speakingTurnStamps, dedupMatchKind: dedupMatchKind,
            matchedRecordId: matchedRecordId, matchedFingerprint: matchedFingerprint,
            speakingFallbackNeedsCacheBackfill: speakingFallbackNeedsCacheBackfill,
            isArchivedMatch: isArchivedMatch, attemptStatus: attemptStatus, isGradedOrReviewed: isGradedOrReviewed,
            canonicalTestKey: canonicalTestKey, canonicalUnitKey: canonicalUnitKey, coveredParts: coveredParts
        )
    }

    public static func == (lhs: PersistedCaptureRichness, rhs: PersistedCaptureRichness) -> Bool {
        lhs.tier == rhs.tier && lhs.detailScore == rhs.detailScore
            && lhs.essayNormalizedText == rhs.essayNormalizedText && lhs.hasUncachedMedia == rhs.hasUncachedMedia
            && lhs.isArchivedMatch == rhs.isArchivedMatch
    }

    public func shouldUpgrade(for incoming: CaptureDraft, attachmentStore: AttachmentStore? = nil) -> Bool {
        if isArchivedMatch || attemptStatus == .archived { return false }
        if case .speaking = incoming, dedupMatchKind == .speakingAudioFallback { return speakingFallbackNeedsCacheBackfill }
        let incomingScore = CaptureRichnessScore.evaluate(incoming, attachmentStore: attachmentStore)
        if incomingScore > richnessScore { return true }
        switch incoming {
        case .objectiveTest(let o):
            let inParts = Set(o.items.map(\.part).filter { $0 > 0 })
            if !inParts.isEmpty && !coveredParts.isEmpty && !inParts.isSubset(of: coveredParts) { return true }
            if hasIncompletePartMaterials && o.materials.contains(where: {
                !$0.contentBlocks.isEmpty || !$0.audioUrl.trimmed.isEmpty || !$0.audioLocalPath.trimmed.isEmpty
            }) { return true }
            if hasUncachedMedia && o.materials.contains(where: {
                !$0.audioUrl.trimmed.isEmpty || !$0.audioLocalPath.trimmed.isEmpty
                    || $0.questionGroups.contains(where: {
                        !($0.imageUrls ?? []).isEmpty || !($0.imageLocalPaths ?? []).isEmpty
                    })
            }) { return true }
            return false
        case .writing(let w):
            let incomingEssay = DatabaseManager.canonicalWritingComparisonText(w.essayText)
            let existingEssay = DatabaseManager.canonicalWritingComparisonText(essayNormalizedText ?? "")
            if !incomingEssay.isEmpty && incomingEssay != existingEssay {
                if isGradedOrReviewed || existingEssay.isEmpty || incomingEssay.count >= existingEssay.count { return true }
            }
            if hasUncachedMedia {
                let hasAnyImg = !w.imageUrl.trimmed.isEmpty || !w.imagePath.trimmed.isEmpty
                    || !w.extraImageUrls.isEmpty || !w.extraImagePaths.isEmpty
                if hasAnyImg { return true }
            }
            return false
        case .speaking(let s):
            let persistedMap = speakingTurnStamps ?? [:]
            for q in s.questions {
                guard let stamp = persistedMap[q.normalizedMergeKey] else { return true }
                if DatabaseManager.isSameSpeakingUserAudio(
                    existingUrl: stamp.userAudioUrl, existingLocal: stamp.userAudioLocalPath,
                    incomingUrl: q.userAudioUrl, incomingLocal: q.userAudioLocalPath, attachmentStore: attachmentStore
                ) {
                    let userNeedsLocal = stamp.userAudioLocalPath.trimmed.isEmpty && q.hasUserAudio
                    let qNeedsUpgrade = PersistedSpeakingTurnStamp(
                        questionAudioUrl: stamp.questionAudioUrl, questionAudioLocalPath: stamp.questionAudioLocalPath
                    ).needsUpgrade(for: PersistedSpeakingTurnStamp(
                        questionAudioUrl: q.questionAudioUrl, questionAudioLocalPath: q.questionAudioLocalPath
                    ))
                    if userNeedsLocal || qNeedsUpgrade { return true }
                    continue
                }
                if stamp.needsUpgrade(for: q.audioStamp) { return true }
            }
            return false
        case .snapshot:
            return false
        }
    }
}

public final class DatabaseManager: @unchecked Sendable {
    public let databasePath: String
    public let isReadOnly: Bool
    public let attachmentStore: AttachmentStore

    internal final class SQLiteConnection: @unchecked Sendable {
        private struct CachedStatement {
            let stmt: OpaquePointer
            var inUse: Bool
            var lastUsedTick: UInt64
        }

        let handle: OpaquePointer
        let isReadOnly: Bool
        let databasePath: String
        weak var owner: DatabaseManager?
        var transactionDepth = 0

        private var statementCache: [String: CachedStatement] = [:]
        private var useTick: UInt64 = 0
        private var controlStmts: [OpaquePointer?] = Array(repeating: nil, count: 5)
        private var isClosed = false

        init(handle: OpaquePointer, isReadOnly: Bool, databasePath: String, owner: DatabaseManager? = nil) {
            self.handle = handle
            self.isReadOnly = isReadOnly
            self.databasePath = databasePath
            self.owner = owner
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
        func lastExtendedErrorCode() -> Int32 { isClosed ? 0 : sqlite3_extended_errcode(handle) }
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
            let rc = DatabaseManager.stepWithRetry(stmt, resetOnRetry: true, owner: owner, sql: sql)
            if rc == SQLITE_ROW { return sqlite3_column_int64(stmt, 0) }
            if rc == SQLITE_DONE { return nil }
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage(), extendedCode: lastExtendedErrorCode())
        }

        func withStatement<T>(_ sql: String, cacheable: Bool = true, _ body: (OpaquePointer) throws -> T) throws -> T {
            guard !isClosed else { throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.") }
            let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let stmt: OpaquePointer
            var cachedKey: String?

            if cacheable, var entry = statementCache[sql], !entry.inUse {
                useTick &+= 1
                entry.inUse = true
                entry.lastUsedTick = useTick
                statementCache[sql] = entry
                stmt = entry.stmt
                cachedKey = sql
                ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: true)
            } else {
                stmt = try prepareRaw(sql)
                if cacheable, statementCache[sql] == nil {
                    var didEvict = false
                    if statementCache.count >= 256,
                       let evictKey = statementCache.filter({ !$0.value.inUse })
                           .min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key,
                       let evicted = statementCache.removeValue(forKey: evictKey)
                    {
                        sqlite3_finalize(evicted.stmt)
                        didEvict = true
                    }
                    useTick &+= 1
                    statementCache[sql] = CachedStatement(stmt: stmt, inUse: true, lastUsedTick: useTick)
                    cachedKey = sql
                    ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: false, eviction: didEvict)
                } else if cacheable {
                    ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: false)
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
                let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                if endNs > startNs {
                    let elapsedNs = endNs - startNs
                    let elapsedMs = Double(elapsedNs) / 1_000_000.0
                    if owner?.isReadyForQueryTelemetry == true {
                        ObsQueryRuntimeTracker.shared.recordQuery(
                            durationMs: elapsedMs, sql: sql, slowThresholdMs: Double(DatabaseManager.slowQueryThresholdNs) / 1_000_000.0
                        )
                    }
                    if elapsedNs >= DatabaseManager.slowQueryThresholdNs {
                        owner?.recordSlowQuery(elapsedMs: elapsedMs, sql: sql)
                    }
                }
            }
            return try body(stmt)
        }

        @inline(__always)
        func stepDone(_ stmt: OpaquePointer, sql: String) throws {
            guard DatabaseManager.stepWithRetry(stmt, owner: owner, sql: sql) == SQLITE_DONE else {
                throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage(), extendedCode: lastExtendedErrorCode())
            }
        }

        @inline(__always)
        func exec<each P: SQLiteBindable>(_ sql: String, _ params: repeat each P, cacheable: Bool = true) throws {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bindParams(stmt, repeat each params)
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
        func queryOne<T, each P: SQLiteBindable>(
            _ sql: String, _ params: repeat each P, cacheable: Bool = true, map: (SQLiteRow) throws -> T
        ) throws -> T? {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bindParams(stmt, repeat each params)
                let rc = DatabaseManager.stepWithRetry(stmt, owner: owner, sql: sql)
                if rc == SQLITE_ROW { return try map(SQLiteRow(stmt: stmt)) }
                if rc == SQLITE_DONE { return nil }
                throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage(), extendedCode: lastExtendedErrorCode())
            }
        }

        @inline(__always)
        func queryInt64<each P: SQLiteBindable>(
            _ sql: String, _ params: repeat each P, cacheable: Bool = true
        ) throws -> Int64? {
            try queryOne(sql, repeat each params, cacheable: cacheable) { $0.i64(0) }
        }

        @inline(__always)
        func exists(_ sql: String, cacheable: Bool = true) throws -> Bool {
            try queryOne(sql, cacheable: cacheable) { _ in true } == true
        }

        @inline(__always)
        func forEachRow<each P: SQLiteBindable>(
            _ sql: String, _ params: repeat each P, cacheable: Bool = true, _ row: (SQLiteRow) throws -> Void
        ) throws {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bindParams(stmt, repeat each params)
                let r = SQLiteRow(stmt: stmt)
                while true {
                    let rc = DatabaseManager.stepWithRetry(stmt, owner: owner, sql: sql)
                    if rc == SQLITE_ROW { try row(r) }
                    else if rc == SQLITE_DONE { break }
                    else {
                        throw DatabaseError.executionFailed(
                            sql: sql, message: lastErrorMessage(), extendedCode: lastExtendedErrorCode()
                        )
                    }
                }
            }
        }

        @inline(__always)
        func queryRows<T, each P: SQLiteBindable>(
            _ sql: String, _ params: repeat each P, cacheable: Bool = true, reserveCapacity capacity: Int = 0,
            map: (SQLiteRow) throws -> T?
        ) throws -> [T] {
            var rows: [T] = []
            if capacity > 0 { rows.reserveCapacity(capacity) }
            try forEachRow(sql, repeat each params, cacheable: cacheable) {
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
                    owner?.recordBusyRetry(rc: rc, attempt: attempt + 1, context: sql)
                    DatabaseManager.sleepForBusyRetry(attempt: attempt)
                    attempt += 1
                    continue
                }
                throw DatabaseError.prepareFailed(sql: sql, message: lastErrorMessage(), extendedCode: lastExtendedErrorCode())
            }
        }
    }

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
        static let rawCaptures   = CacheDomain(rawValue: 1 << 8)
        static let reviewDrills  = CacheDomain(rawValue: 1 << 9)

        static let all: CacheDomain = [
            .settings, .dashboard, .objectiveLogs, .questionItems, .materials,
            .studyClips, .writing, .speaking, .rawCaptures, .reviewDrills,
        ]
        static let dashboardCoreReadDomains: CacheDomain = [
            .dashboard, .objectiveLogs, .questionItems, .writing, .speaking,
            .rawCaptures, .reviewDrills,
        ]
        static let dashboardReadDomains: CacheDomain = [
            .dashboard, .objectiveLogs, .questionItems, .writing, .speaking,
            .rawCaptures, .reviewDrills, .studyClips,
        ]
        static let diagnosticsReadDomains: CacheDomain = [.dashboard, .objectiveLogs, .questionItems, .writing, .speaking]
        static let officialRecordsReadDomains: CacheDomain = [.objectiveLogs, .questionItems, .writing, .speaking]
        static let objectiveLogReadDomains: CacheDomain = [.objectiveLogs, .questionItems]
        static let materialBackfillReadDomains: CacheDomain = [.materials, .questionItems]
        static let writingReadDomains: CacheDomain = .writing
        static let captureRichnessReadDomains: CacheDomain = [.objectiveLogs, .questionItems, .materials, .writing, .speaking]
        static let reviewDrillsReadDomains: CacheDomain = [
            .reviewDrills, .objectiveLogs, .questionItems, .writing, .speaking,
        ]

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
        let mastered: ClipMasteredFilter, filter: ClipNavigationFilter, priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder
    }
    private typealias QuestionGroupImageBackfillState = (remoteImageCount: Int, localImagePaths: [String], requiresVisualDiagram: Bool)
    private typealias MaterialPartBackfillState = (hasBlocks: Bool, audioLocalPath: String, groupImages: [QuestionGroupImageBackfillState])
    private typealias LogMaterialBackfillSummary = (expectedParts: Set<Int>, partsByNumber: [Int: MaterialPartBackfillState])
    private typealias WritingClipLightEntry = (selectedText: String, createdAt: String, id: Int64)
    private typealias WritingClipSourceBucket = (sourceTest: String, entries: [WritingClipLightEntry])
    private struct WritingClipMatchCacheKey: Hashable {
        let taskType: WritingTaskType, testName: String, promptText: String
    }
    private struct CaptureRichnessCacheKey: Hashable {
        let fingerprint: String
        let scope: String
    }
    private typealias CachedCaptureRichnessEntry = (value: PersistedCaptureRichness?, dbAttachmentEpoch: UInt64, storeMutationEpoch: UInt64)

    private struct ReadCache {
        static let maxKeyedEntries = 64, maxHeavyClipEntries = 12, maxReviewLogEntries = 24, maxDashboardEntries = 4
        var settings: [String: String]?, dashboardDiagnostics: DashboardDiagnostics?, officialBandRecords: [OfficialBandRecord]?
        var dashboardSnapshots: [Int: DashboardSnapshot] = [:], dashboardCoreSnapshots: [Int: DashboardSnapshot] = [:]
        var practiceLogs: [String: [PracticeLog]] = [:]
        var studyClipsNav: [StudyClipsNavKey: ClipListResult] = [:]
        var clipsForConsolidation: [ClipNavigationFilter: [StudyClip]] = [:], clipCounts: [ClipNavigationFilter: Int] = [:]
        var studyClipById: [Int64: StudyClip] = [:], writingClipsBySource: [WritingClipSourceBucket]?
        var writingClippedTexts: [WritingClipMatchCacheKey: [String]] = [:], persistedCaptureRichness: [CaptureRichnessCacheKey: CachedCaptureRichnessEntry] = [:]
        var questionItems: [Int64: [QuestionItem]] = [:], practiceMaterials: [Int64: [PracticeMaterial]] = [:]
        var materialBackfillSummary: [Int64: LogMaterialBackfillSummary]?
        var writingSubmissions: [WritingSubmission]?, writingSubmissionsAll: [WritingSubmission]?, writingSubmissionById: [Int64: WritingSubmission] = [:]
        var speakingSessions: [SpeakingSession]?, speakingSessionsAll: [SpeakingSession]?, speakingSessionById: [Int64: SpeakingSession] = [:], speakingTurns: [Int64: [SpeakingTurn]] = [:]
        var pendingRawCaptureCount: Int?
        var reviewDrillsByTarget: [ReviewDrillTarget: [ReviewDrillRecord]] = [:]
        var reviewDrillProgressMap: [ReviewDrillSkill: [Int64: ReviewDrillProgressSummary]] = [:]

        mutating func clearAll() { self = ReadCache() }

        mutating func clear(_ domains: CacheDomain) {
            if domains == .all { self = ReadCache(); return }
            if domains.contains(.settings) { settings = nil }
            if !domains.isDisjoint(with: .dashboardReadDomains) { dashboardSnapshots = [:] }
            if !domains.isDisjoint(with: .dashboardCoreReadDomains) { dashboardCoreSnapshots = [:] }
            if !domains.isDisjoint(with: .diagnosticsReadDomains) { dashboardDiagnostics = nil }
            if !domains.isDisjoint(with: .officialRecordsReadDomains) { officialBandRecords = nil }
            if !domains.isDisjoint(with: .objectiveLogReadDomains) { practiceLogs = [:] }
            if domains.contains(.questionItems) { questionItems = [:] }
            if domains.contains(.materials) { practiceMaterials = [:] }
            if !domains.isDisjoint(with: .materialBackfillReadDomains) { materialBackfillSummary = nil }
            if domains.contains(.studyClips) {
                studyClipsNav = [:]; clipsForConsolidation = [:]; clipCounts = [:]
                studyClipById = [:]; writingClipsBySource = nil; writingClippedTexts = [:]
            }
            if !domains.isDisjoint(with: .writingReadDomains) { writingSubmissions = nil; writingSubmissionsAll = nil; writingSubmissionById = [:] }
            if !domains.isDisjoint(with: .captureRichnessReadDomains) { persistedCaptureRichness = [:] }
            if domains.contains(.speaking) { speakingSessions = nil; speakingSessionsAll = nil; speakingSessionById = [:]; speakingTurns = [:] }
            if domains.contains(.rawCaptures) { pendingRawCaptureCount = nil }
            if !domains.isDisjoint(with: .reviewDrillsReadDomains) { reviewDrillsByTarget = [:]; reviewDrillProgressMap = [:] }
        }

        static func insertBounded<K: Hashable, V>(_ value: V, forKey key: K, into dict: inout [K: V], limit: Int = maxKeyedEntries) {
            if dict.count >= limit && dict[key] == nil {
                dict.removeAll(keepingCapacity: true)
                ObsQueryRuntimeTracker.shared.recordReadCache(hit: false, eviction: true)
            }
            dict[key] = value
        }
    }

    private final class UnsafeSendableBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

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
    private var isReadyForQueryTelemetry = false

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

    private struct ExternalFileStamp: Equatable {
        let walIno: ino_t
        let walSize: off_t
        let walMtimeSec: Int
        let walMtimeNsec: Int
    }

    private let cacheLock = UnfairLock()
    private var versionCheckConn: SQLiteConnection?
    private var walStatFd: Int32 = -1
    private var cachedFileStamp: ExternalFileStamp?
    private var externalChangeEpoch: Int64 = 0
    private var lastObservedDataVersion: Int64? = nil
    private var readCache = ReadCache()
    private var mutationEpoch: UInt64 = 1
    private var domainEpochs = DomainEpochs()
    private var domainInFlight = DomainInFlight()
    private var attachmentWriteEpoch: UInt64 = 0
    private var inFlightWrites: Int = 0
    private var inFlightObservabilityWrites: Int = 0
    private var lastAllStudyClipCountHint: Int = 256

    private let runtimeMetricsLock = UnfairLock()
    private var busyRetryCountValue: Int64 = 0
    private var slowQueryCountValue: Int64 = 0
    private var maxQueryMsValue: Double = 0

    internal static let currentSchemaVersionString = "13.0"
    private static let currentUserVersion: Int64 = 1300
    private static let maxBusyRetries = 6
    private static let busyRetryBaseMicros: UInt32 = 2_000
    internal static let slowQueryThresholdNs: UInt64 = 100_000_000

    public var currentMutationEpoch: UInt64 { cacheLock.withLock { mutationEpoch } }

    public func runtimeMetrics() -> DatabaseRuntimeMetrics {
        runtimeMetricsLock.withLock {
            DatabaseRuntimeMetrics(
                busy_retry_count: busyRetryCountValue,
                slow_query_count: slowQueryCountValue,
                max_query_ms: (maxQueryMsValue * 1000.0).rounded() / 1000.0
            )
        }
    }

    internal func recordBusyRetry(rc: Int32, attempt: Int, context: String) {
        runtimeMetricsLock.withLock { busyRetryCountValue += 1 }
        ObsLog.database.warning(
            "SQLite busy/locked retry #\(attempt) (rc=\(rc)) on \(Self.abbreviatedSQL(context), privacy: .public)"
        )
    }

    internal func recordSlowQuery(elapsedMs: Double, sql: String) {
        runtimeMetricsLock.withLock {
            slowQueryCountValue += 1
            if elapsedMs > maxQueryMsValue { maxQueryMsValue = elapsedMs }
        }
        ObsLog.database.warning(
            "Slow SQLite query (\(String(format: "%.1f", elapsedMs), privacy: .public)ms): \(Self.abbreviatedSQL(sql), privacy: .public)"
        )
    }

    private static func abbreviatedSQL(_ sql: String) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(sql)
        return collapsed.count > 160 ? String(collapsed.prefix(159)) + "…" : collapsed
    }

    private func invalidateAllCacheLocked() {
        readCache.clearAll()
        mutationEpoch &+= 1
        domainEpochs.bump(.all)
        studyClipDedupResetEpoch &+= 1
    }

    public func invalidateReadCache() { cacheLock.withLock { invalidateAllCacheLocked() } }

    public nonisolated func performAsync<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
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

    private static func repoLocalDataDirectory(currentDirectoryPath: String, bundleURL: URL) -> URL? {
        func dataDir(in parent: URL) -> URL? { existingDirectoryURL(at: parent.appendingPathComponent("data", isDirectory: true)) }
        if !currentDirectoryPath.isEmpty {
            let cwd = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true).standardizedFileURL
            if let hit = dataDir(in: cwd) { return hit }
            if FileManager.default.fileExists(atPath: cwd.appendingPathComponent("Package.swift").path),
               let hit = dataDir(in: cwd.deletingLastPathComponent()) { return hit }
        }
        if bundleURL.pathExtension.lowercased() == "app" {
            let std = bundleURL.standardizedFileURL
            let sym = bundleURL.resolvingSymlinksInPath().standardizedFileURL
            for base in (sym.path == std.path ? [std] : [std, sym]) {
                let parent = base.deletingLastPathComponent()
                if let hit = dataDir(in: parent) ?? dataDir(in: parent.deletingLastPathComponent()) { return hit }
            }
        }
        return nil
    }

    private static func defaultApplicationSupportDirectory(
        environment: [String: String], applicationSupportDirectory: URL?
    ) -> URL {
        func appSupport(home: String) -> URL {
            URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        if let applicationSupportDirectory { return applicationSupportDirectory.standardizedFileURL }
        if let envHome = DataDomainUtil.nonEmpty(environment["HOME"]) { return appSupport(home: envHome) }
        if let sys = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return sys.standardizedFileURL
        }
        return appSupport(home: NSHomeDirectory())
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

    public init(path: String? = nil, readOnly: Bool = false) throws {
        let resolved = path ?? Self.resolveDatabasePath()
        self.databasePath = resolved
        self.isReadOnly = readOnly
        self.attachmentStore = AttachmentStore(databasePath: resolved)
        self.isInMemoryDatabase = (resolved == ":memory:" || resolved.hasPrefix("file::memory:"))
        if readOnly {
            try openReadOnlyMode()
        } else {
            try openAndInitialize()
        }
        self.isReadyForQueryTelemetry = true
    }

    deinit {
        readPoolLock.withLock {
            for conn in idleReadConnections { conn.close() }
            idleReadConnections.removeAll(keepingCapacity: false)
        }
        cacheLock.withLock {
            versionCheckConn?.close()
            versionCheckConn = nil
            if walStatFd >= 0 {
                close(walStatFd)
                walStatFd = -1
            }
            cachedFileStamp = nil
            readCache.clearAll()
        }
        writeConn?.close()
        writeConn = nil
    }

    private static let readSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;
    PRAGMA cache_size = -16000; PRAGMA mmap_size = 67108864;
    """
    private static let versionProbePragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA cache_size = 16; PRAGMA mmap_size = 0;
    """
    private static let writeSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
    PRAGMA temp_store = MEMORY; PRAGMA cache_size = -16000; PRAGMA mmap_size = 67108864;
    """

    private func openSQLiteHandle(flags: Int32, pathOverride: String? = nil) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let targetPath = pathOverride ?? databasePath
        let rc = sqlite3_open_v2(targetPath, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let extCode = handle.map { sqlite3_extended_errcode($0) } ?? rc
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            if let handle { sqlite3_close_v2(handle) }
            throw DatabaseError.openFailed(path: databasePath, message: message, extendedCode: extCode)
        }
        return opened
    }

    private func canUseImmutableReadOnlyFallback(for error: Error) -> Bool {
        guard isReadOnly, !isInMemoryDatabase,
              let dbError = error as? DatabaseError,
              let extCode = dbError.sqliteExtendedCode
        else { return false }
        let primary = extCode & 0xFF
        guard primary == SQLITE_CANTOPEN || primary == SQLITE_READONLY else { return false }
        var walStat = Darwin.stat()
        let hasNonEmptyWAL = (stat(databasePath + "-wal", &walStat) == 0 && walStat.st_size > 0)
        return !hasNonEmptyWAL
    }

    private func immutableReadOnlyURI() -> String {
        URL(fileURLWithPath: databasePath).standardizedFileURL.absoluteString + "?mode=ro&immutable=1"
    }

    private func openReadOnlyConnection(pragmasSQL: String) throws -> SQLiteConnection {
        let baseFlags = SQLITE_OPEN_READONLY | (isReadOnly ? SQLITE_OPEN_FULLMUTEX : SQLITE_OPEN_NOMUTEX)
        func openAndInit(flags: Int32, pathOverride: String? = nil) throws -> SQLiteConnection {
            let handle = try openSQLiteHandle(flags: flags, pathOverride: pathOverride)
            let conn = SQLiteConnection(handle: handle, isReadOnly: true, databasePath: databasePath, owner: self)
            do {
                try executeRaw(pragmasSQL, on: conn)
                if isReadOnly {
                    _ = try conn.queryInt64("SELECT 1 FROM sqlite_master LIMIT 1;", cacheable: false)
                }
                return conn
            } catch {
                conn.close()
                throw error
            }
        }
        do {
            return try openAndInit(flags: baseFlags)
        } catch {
            guard canUseImmutableReadOnlyFallback(for: error) else { throw error }
            return try openAndInit(flags: baseFlags | SQLITE_OPEN_URI, pathOverride: immutableReadOnlyURI())
        }
    }

    private func openReadOnlyMode() throws {
        if isInMemoryDatabase {
            throw DatabaseError.openFailed(path: databasePath, message: "In-memory database cannot be opened in read-only mode.")
        }
        var st = Darwin.stat()
        guard stat(databasePath, &st) == 0 else {
            let err = errno
            throw DatabaseError.openFailed(
                path: databasePath,
                message: "Database file does not exist or is unreadable (errno=\(err): \(String(cString: strerror(err))))."
            )
        }
        let conn = try openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        readPoolLock.withLock { idleReadConnections.append(conn) }
    }

    private static func shouldDiscardConnection(for error: Error) -> Bool {
        switch error {
        case DatabaseError.openFailed:
            return true
        case DatabaseError.prepareFailed(_, _, let code), DatabaseError.executionFailed(_, _, let code):
            let primary = code & 0xFF
            return primary == SQLITE_CORRUPT || primary == SQLITE_IOERR || primary == SQLITE_SCHEMA
                || primary == SQLITE_NOTADB || primary == SQLITE_PROTOCOL
        default:
            return false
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
            if Self.shouldDiscardConnection(for: error) {
                shouldDiscard = true
                ObsLog.database.error(
                    "Evicting pooled read connection after SQLite error: \(ObsSanitizer.sanitizeText(error.localizedDescription), privacy: .public)"
                )
            }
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

    private typealias ReadSlotBox<T> = UnsafeSendableBox<Result<T, Error>?>

    private func dispatchReadSlot<T>(
        _ slot: ReadPoolSlot, group: DispatchGroup, _ work: @escaping @Sendable (SQLiteConnection) throws -> T
    ) -> ReadSlotBox<T> {
        let box = ReadSlotBox<T>(nil)
        group.enter()
        Self.asyncWorkQueue.async {
            defer { group.leave() }
            do { box.value = .success(try self.runOnReadSlot(slot, work)) }
            catch { box.value = .failure(error) }
        }
        return box
    }

    private func fanOutReadSlots<T>(
        _ slots: [ReadPoolSlot], group: DispatchGroup, _ work: @escaping @Sendable (Int, SQLiteConnection) throws -> T
    ) -> [ReadSlotBox<T>] {
        slots.enumerated().map { idx, slot in dispatchReadSlot(slot, group: group) { try work(idx, $0) } }
    }

    private static func unwrapReadBoxes<T>(_ boxes: [ReadSlotBox<T>]) throws -> [T]? {
        var out: [T] = []
        out.reserveCapacity(boxes.count)
        for box in boxes {
            guard let res = box.value else { return nil }
            out.append(try res.get())
        }
        return out
    }

    private func runParallelReadSlices<T>(
        extraSlots: [ReadPoolSlot], local: () throws -> T, remote: @escaping @Sendable (Int, SQLiteConnection) throws -> T
    ) throws -> [T]? {
        let group = DispatchGroup()
        let boxes = fanOutReadSlots(extraSlots, group: group, remote)
        let first = Result { try local() }
        group.wait()
        guard let rest = try Self.unwrapReadBoxes(boxes) else { return nil }
        return [try first.get()] + rest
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

    private func performReadTx<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try performRead { conn in try inReadTransaction(on: conn) { try body(conn) } }
    }

    private func performWrite<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false, _ body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try executeSerializedWrite(invalidating: domains, invalidateAttachments: invalidateAttachments) { (try body($0), true) }
    }

    private func performWriteTx<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false, _ body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try performWrite(invalidating: domains, invalidateAttachments: invalidateAttachments) { conn in
            try inTransaction(on: conn) { try body(conn) }
        }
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
        if isReadOnly { throw DatabaseError.readOnlyDatabase }
        return try writeQueue.sync {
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
                    guard committed else { return }
                    var syncedProbeDV: Int64?
                    var syncedFileStamp: ExternalFileStamp?
                    if !isInMemoryDatabase, let probeConn = versionCheckConn {
                        let stampBefore = probeExternalFileStampLocked()
                        do {
                            if let probeDV = try probeConn.queryDataVersion() {
                                syncedProbeDV = probeDV
                                syncedFileStamp = stampBefore
                            }
                        } catch {
                            handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "Post-write data_version sync failed")
                        }
                    }
                    let writerDV = try? conn.queryDataVersion()
                    let externalChanged: Bool
                    if let writerDV {
                        externalChanged = hasWriteConnDataVersion && writerDV != lastWriteConnDataVersion
                        lastWriteConnDataVersion = writerDV
                        hasWriteConnDataVersion = true
                    } else {
                        externalChanged = versionCheckConn != nil
                    }
                    if externalChanged {
                        externalChangeEpoch &+= 1
                    }
                    if isObservability {
                        if externalChanged {
                            invalidateAllCacheLocked()
                            shouldInvalidateDedup = true
                            attachmentWriteEpoch &+= 1
                        }
                    } else if didMutate {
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
                    } else if externalChanged {
                        invalidateAllCacheLocked()
                        shouldInvalidateDedup = true
                        attachmentWriteEpoch &+= 1
                    }
                    if let syncedProbeDV {
                        lastObservedDataVersion = syncedProbeDV
                        cachedFileStamp = syncedFileStamp
                    } else {
                        cachedFileStamp = nil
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
        guard !isInMemoryDatabase else { return nil }
        do {
            let opened = try openReadOnlyConnection(pragmasSQL: Self.versionProbePragmasSQL)
            versionCheckConn = opened
            return opened
        } catch {
            ObsLog.database.error(
                "Failed opening version probe connection: \(ObsSanitizer.sanitizeText(error.localizedDescription), privacy: .public)"
            )
            return nil
        }
    }

    private func handleVersionProbeErrorLocked(_ error: Error, probeConn: SQLiteConnection, label: String) {
        ObsLog.database.error("\(label, privacy: .public): \(ObsSanitizer.sanitizeText(error.localizedDescription), privacy: .public)")
        cachedFileStamp = nil
        if Self.shouldDiscardConnection(for: error) {
            probeConn.close()
            versionCheckConn = nil
            lastObservedDataVersion = nil
        }
    }

    private func probeExternalFileStampLocked() -> ExternalFileStamp? {
        guard !isInMemoryDatabase else { return nil }
        if walStatFd < 0 {
            let fd = open(databasePath + "-wal", O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            walStatFd = fd
        }
        var walSt = Darwin.stat()
        guard fstat(walStatFd, &walSt) == 0, walSt.st_nlink > 0 else {
            close(walStatFd)
            walStatFd = -1
            return nil
        }
        return ExternalFileStamp(
            walIno: walSt.st_ino, walSize: walSt.st_size,
            walMtimeSec: walSt.st_mtimespec.tv_sec, walMtimeNsec: walSt.st_mtimespec.tv_nsec
        )
    }

    @discardableResult
    private func refreshExternalDataVersionLocked() -> Bool {
        if isInMemoryDatabase || inFlightWrites > 0 || inFlightObservabilityWrites > 0 { return false }
        if lastObservedDataVersion != nil, let expected = cachedFileStamp,
           let current = probeExternalFileStampLocked(), current == expected
        {
            return false
        }
        guard let probeConn = ensureVersionProbeLocked() else {
            cachedFileStamp = nil
            externalChangeEpoch &+= 1
            invalidateAllCacheLocked()
            return true
        }
        let stampBefore = probeExternalFileStampLocked()
        let currentDV: Int64?
        do {
            currentDV = try probeConn.queryDataVersion()
        } catch {
            handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "Version probe PRAGMA data_version failed")
            externalChangeEpoch &+= 1
            invalidateAllCacheLocked()
            return true
        }
        guard let currentDV else {
            cachedFileStamp = nil
            externalChangeEpoch &+= 1
            invalidateAllCacheLocked()
            return true
        }
        cachedFileStamp = stampBefore
        guard let previousDV = lastObservedDataVersion else {
            lastObservedDataVersion = currentDV
            return false
        }
        guard currentDV != previousDV else { return false }
        lastObservedDataVersion = currentDV
        externalChangeEpoch &+= 1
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
        if let hit = state.value ?? nil {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return .hit(hit)
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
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
            let conn = SQLiteConnection(handle: try openSQLiteHandle(flags: flags), isReadOnly: false, databasePath: databasePath, owner: self)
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

    private static let expectedSchemaIndexNames: [String] = extractIndexNames(from: schemaIndexesSQL)

    private static func sqlQuotedList(_ items: [String]) -> String { items.map { "'\($0)'" }.joined(separator: ", ") }

    private static let fastSchemaReadySQL = """
    SELECT CASE WHEN
        SUM(CASE WHEN type = 'table' AND name IN (
            'settings', 'practice_logs', 'question_items', 'practice_materials', 'raw_captures',
            'writing_submissions', 'speaking_sessions', 'speaking_turns', 'study_clips',
            'review_drills', 'obs_sessions', 'obs_ui_events', 'obs_audio_play_spans',
            'obs_capture_runs', 'obs_perf_samples'
        ) THEN 1 ELSE 0 END) = 15
        AND SUM(CASE WHEN type = 'index' AND name IN (\(sqlQuotedList(expectedSchemaIndexNames))) THEN 1 ELSE 0 END) = \(expectedSchemaIndexNames.count)
    THEN 1 ELSE 0 END FROM sqlite_master;
    """

    private static let coldOpenProbeSQL = """
    SELECT (SELECT journal_mode FROM pragma_journal_mode), (SELECT user_version FROM pragma_user_version),
           (SELECT data_version FROM pragma_data_version),
           (\(fastSchemaReadySQL.trimmingCharacters(in: CharacterSet(charactersIn: "; \n\r\t"))));
    """

    private func queryColdOpenProbeUnlocked(on conn: SQLiteConnection) throws -> ColdOpenProbe? {
        try conn.queryOne(Self.coldOpenProbeSQL, cacheable: false) { r in
            (r.str(0).lowercased() == "wal", r.i64(3) == 1, r.i64(1), r.i64(2))
        }
    }

    private func ensureSchemaUnlocked(
        on conn: SQLiteConnection, knownUserVersion: Int64? = nil, knownSchemaReady: Bool? = nil
    ) throws {
        let uv = knownUserVersion ?? (try? conn.queryInt64("PRAGMA user_version;", cacheable: false))
        if let uv, uv >= Self.currentUserVersion {
            let ready = knownSchemaReady ?? (((try? conn.queryInt64(Self.fastSchemaReadySQL, cacheable: false)) ?? 0) == 1)
            if ready { return }
        }

        try inTransaction(on: conn) {
            try executeRaw(Self.schemaSQL, on: conn)
            try ensureV13SchemaMigrationUnlocked(currentUserVersion: uv ?? 0, on: conn)
            try executeRaw(Self.schemaIndexesSQL, on: conn)
            try seedDefaultSettingsUnlocked(on: conn)
            try executeRaw("PRAGMA user_version = \(Self.currentUserVersion);", on: conn)
        }
        try executeRaw("PRAGMA foreign_keys = ON;", on: conn)
        conn.clearStatementCache()
        invalidateStudyClipDedupCacheUnlocked()
    }

    private func tableColumnNamesUnlocked(table: String, on conn: SQLiteConnection) throws -> Set<String> {
        var cols = Set<String>()
        try conn.forEachRow("PRAGMA table_info(\(table));", cacheable: false) { r in
            cols.insert(r.str(1).lowercased())
        }
        return cols
    }

    private static func decodePartsMask(_ mask: Int) -> [Int] {
        var parts: [Int] = []
        if (mask & 1) != 0 { parts.append(1) }
        if (mask & 2) != 0 { parts.append(2) }
        if (mask & 4) != 0 { parts.append(3) }
        if (mask & 8) != 0 { parts.append(4) }
        return parts
    }

    private func ensureV13SchemaMigrationUnlocked(currentUserVersion uv: Int64, on conn: SQLiteConnection) throws {
        var addedAnyColumn = false
        let v13Columns: [(name: String, def: String)] = [
            ("canonical_test_key", "TEXT NOT NULL DEFAULT ''"),
            ("canonical_unit_key", "TEXT NOT NULL DEFAULT ''"),
            ("source_entity_id", "TEXT NOT NULL DEFAULT ''"),
            ("attempt_status", "TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))"),
        ]
        for table in ["practice_logs", "writing_submissions", "speaking_sessions"] {
            let existing = try tableColumnNamesUnlocked(table: table, on: conn)
            for col in v13Columns where !existing.contains(col.name) {
                try executeRaw("ALTER TABLE \(table) ADD COLUMN \(col.name) \(col.def);", on: conn)
                addedAnyColumn = true
            }
        }
        let hasUniqueIndexes = ((try? conn.queryInt64(
            """
            SELECT CASE WHEN COUNT(*) = 4 THEN 1 ELSE 0 END FROM sqlite_master
            WHERE type = 'index' AND name IN (
                'idx_logs_active_canonical', 'idx_writing_active_canonical',
                'idx_speaking_active_canonical', 'idx_sturns_session_qkey_uniq'
            );
            """, cacheable: false
        )) ?? 0) == 1
        guard uv < 1300 || addedAnyColumn || !hasUniqueIndexes else { return }

        // 1. Deduplicate case-variant speaking_turns inside the same session before creating idx_sturns_session_qkey_uniq
        struct TurnMigRow {
            let id: Int64, sessionId: Int64, keyLower: String, hasAnalysis: Bool, hasTranscript: Bool
            let hasLocalUserAudio: Bool, qUrl: String, qLocal: String, uUrl: String, uLocal: String
            let transcript: String, analysis: String, modelText: String, modelLocal: String
        }
        var dupTurnGroups: [String: [TurnMigRow]] = [:]
        try conn.forEachRow(
            """
            SELECT id, session_id, LOWER(source_question_key), analysis_json, user_transcript,
                   question_audio_url, question_audio_local_path, user_audio_url, user_audio_local_path,
                   model_answer_text, model_answer_audio_local_path
            FROM speaking_turns WHERE source_question_key != '';
            """, cacheable: false
        ) { r in
            let sid = r.i64(1), keyLower = r.str(2)
            let analysis = r.str(3), tr = r.str(4), uLocal = r.str(8)
            dupTurnGroups["\(sid)|\(keyLower)", default: []].append(TurnMigRow(
                id: r.i64(0), sessionId: sid, keyLower: keyLower,
                hasAnalysis: !analysis.trimmed.isEmpty && analysis.trimmed != "{}",
                hasTranscript: !tr.trimmed.isEmpty,
                hasLocalUserAudio: !uLocal.trimmed.isEmpty,
                qUrl: r.str(5), qLocal: r.str(6), uUrl: r.str(7), uLocal: uLocal,
                transcript: tr, analysis: analysis, modelText: r.str(9), modelLocal: r.str(10)
            ))
        }
        for group in dupTurnGroups.values where group.count > 1 {
            let sorted = group.sorted { a, b in
                if a.hasAnalysis != b.hasAnalysis { return a.hasAnalysis }
                if a.hasTranscript != b.hasTranscript { return a.hasTranscript }
                if a.hasLocalUserAudio != b.hasLocalUserAudio { return a.hasLocalUserAudio }
                return a.id > b.id
            }
            let keeper = sorted[0]
            var (qUrl, qLocal, uUrl, uLocal, tr, analysis, mText, mLocal) = (
                keeper.qUrl, keeper.qLocal, keeper.uUrl, keeper.uLocal,
                keeper.transcript, keeper.analysis, keeper.modelText, keeper.modelLocal
            )
            for dup in sorted.dropFirst() {
                if qUrl.trimmed.isEmpty && !dup.qUrl.trimmed.isEmpty { qUrl = dup.qUrl }
                if qLocal.trimmed.isEmpty && !dup.qLocal.trimmed.isEmpty { qLocal = dup.qLocal }
                if uUrl.trimmed.isEmpty && !dup.uUrl.trimmed.isEmpty { uUrl = dup.uUrl }
                if uLocal.trimmed.isEmpty && !dup.uLocal.trimmed.isEmpty { uLocal = dup.uLocal }
                if tr.trimmed.isEmpty && !dup.transcript.trimmed.isEmpty { tr = dup.transcript }
                if (analysis.trimmed.isEmpty || analysis.trimmed == "{}") && dup.hasAnalysis { analysis = dup.analysis }
                if mText.trimmed.isEmpty && !dup.modelText.trimmed.isEmpty { mText = dup.modelText }
                if mLocal.trimmed.isEmpty && !dup.modelLocal.trimmed.isEmpty { mLocal = dup.modelLocal }
                try conn.exec("UPDATE review_drills SET speaking_turn_id = ? WHERE speaking_turn_id = ?;", keeper.id, dup.id)
                try conn.exec("DELETE FROM speaking_turns WHERE id = ?;", dup.id)
            }
            try conn.exec(
                """
                UPDATE speaking_turns SET question_audio_url = ?, question_audio_local_path = ?,
                    user_audio_url = ?, user_audio_local_path = ?, user_transcript = ?,
                    analysis_json = ?, model_answer_text = ?, model_answer_audio_local_path = ?
                WHERE id = ?;
                """,
                qUrl, qLocal, uUrl, uLocal, tr, analysis, mText, mLocal, keeper.id
            )
        }

        // 2. Backfill practice_logs canonical identity & auto-archive any duplicate active rows (never deleting!)
        struct LogMigRow {
            let id: Int64, skill: Skill, practicedDate: String, testName: String, bandScore: Double?
            let totalQ: Int, coveredMask: Int, matCount: Int, hasReview: Bool
            let fp: String, url: String, status: String
            var testKey: String, unitKey: String, entityId: String
        }
        var logRows: [LogMigRow] = []
        try conn.forEachRow(
            """
            SELECT pl.id, pl.skill, pl.practiced_date, pl.test_name, pl.band_score,
                   (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id),
                   COALESCE((SELECT MAX(CASE WHEN qi.part = 1 THEN 1 ELSE 0 END)
                                  + MAX(CASE WHEN qi.part = 2 THEN 2 ELSE 0 END)
                                  + MAX(CASE WHEN qi.part = 3 THEN 4 ELSE 0 END)
                                  + MAX(CASE WHEN qi.part = 4 THEN 8 ELSE 0 END)
                             FROM question_items qi WHERE qi.log_id = pl.id), 0),
                   (SELECT COUNT(*) FROM practice_materials pm WHERE pm.log_id = pl.id),
                   CASE WHEN EXISTS(SELECT 1 FROM question_items qi WHERE qi.log_id = pl.id
                                    AND (TRIM(qi.agy_error_type) != '' OR TRIM(qi.agy_diagnosis) != ''
                                         OR TRIM(qi.evidence_anchor_json) NOT IN ('', '{}')))
                             OR EXISTS(SELECT 1 FROM review_drills rd WHERE rd.log_id = pl.id)
                        THEN 1 ELSE 0 END,
                   pl.capture_fingerprint, pl.source_url, pl.attempt_status,
                   pl.canonical_test_key, pl.canonical_unit_key, pl.source_entity_id
            FROM practice_logs pl;
            """, cacheable: false
        ) { r in
            guard let sk = r.skill(1) else { return }
            let covered = Set(Self.decodePartsMask(r.i(6)))
            let resolved = CanonicalTestIdentity.resolveObjective(
                testName: r.str(3), skill: sk, totalQuestions: r.i(5), coveredParts: covered,
                bandScore: r.optDbl(4), sourceEntityId: r.str(14), sourceUrl: r.str(10), captureFingerprint: r.str(9)
            )
            logRows.append(LogMigRow(
                id: r.i64(0), skill: sk, practicedDate: r.str(2), testName: r.str(3), bandScore: r.optDbl(4),
                totalQ: r.i(5), coveredMask: r.i(6), matCount: r.i(7), hasReview: r.bool(8),
                fp: r.str(9), url: r.str(10), status: r.str(11),
                testKey: resolved.canonicalTestKey, unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId
            ))
        }
        var activeLogsByCanon: [String: [LogMigRow]] = [:]
        for row in logRows {
            try conn.exec(
                "UPDATE practice_logs SET canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ? WHERE id = ?;",
                row.testKey, row.unitKey, row.entityId, row.id
            )
            if row.status == "active" && !row.testKey.isEmpty {
                activeLogsByCanon["\(row.skill.rawValue)|\(row.testKey)|\(row.unitKey)", default: []].append(row)
            }
        }
        for group in activeLogsByCanon.values where group.count > 1 {
            let sorted = group.sorted { a, b in
                if a.hasReview != b.hasReview { return a.hasReview }
                if a.totalQ != b.totalQ { return a.totalQ > b.totalQ }
                if a.matCount != b.matCount { return a.matCount > b.matCount }
                if a.practicedDate != b.practicedDate { return a.practicedDate > b.practicedDate }
                return a.id > b.id
            }
            for dup in sorted.dropFirst() {
                try conn.exec("UPDATE practice_logs SET attempt_status = 'archived' WHERE id = ?;", dup.id)
            }
        }

        // 3. Backfill writing_submissions canonical identity & auto-archive duplicates
        struct WritingMigRow {
            let id: Int64, taskType: WritingTaskType, practicedDate: String, wordCount: Int, essayLen: Int
            let hasReview: Bool, status: String
            let testKey: String, unitKey: String, entityId: String
        }
        var writingRows: [WritingMigRow] = []
        try conn.forEachRow(
            """
            SELECT ws.id, ws.task_type, ws.practiced_date, ws.test_name, ws.word_count, LENGTH(ws.essay_text),
                   CASE WHEN ws.status = 'graded' OR ws.band_overall IS NOT NULL
                             OR TRIM(ws.review_json) NOT IN ('', '{}')
                             OR EXISTS(SELECT 1 FROM review_drills rd WHERE rd.writing_submission_id = ws.id)
                        THEN 1 ELSE 0 END,
                   ws.capture_fingerprint, ws.source_url, ws.attempt_status, ws.source_entity_id
            FROM writing_submissions ws;
            """, cacheable: false
        ) { r in
            guard let tt = WritingTaskType(rawValue: r.str(1)) else { return }
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: r.str(3), taskType: tt, sourceEntityId: r.str(10),
                sourceUrl: r.str(8), captureFingerprint: r.str(7)
            )
            writingRows.append(WritingMigRow(
                id: r.i64(0), taskType: tt, practicedDate: r.str(2), wordCount: r.i(4), essayLen: r.i(5),
                hasReview: r.bool(6), status: r.str(9),
                testKey: resolved.canonicalTestKey, unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId
            ))
        }
        var activeWritingByCanon: [String: [WritingMigRow]] = [:]
        for row in writingRows {
            try conn.exec(
                "UPDATE writing_submissions SET canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ? WHERE id = ?;",
                row.testKey, row.unitKey, row.entityId, row.id
            )
            if row.status == "active" && !row.testKey.isEmpty {
                activeWritingByCanon["\(row.taskType.rawValue)|\(row.testKey)|\(row.unitKey)", default: []].append(row)
            }
        }
        for group in activeWritingByCanon.values where group.count > 1 {
            let sorted = group.sorted { a, b in
                if a.hasReview != b.hasReview { return a.hasReview }
                if a.essayLen != b.essayLen { return a.essayLen > b.essayLen }
                if a.wordCount != b.wordCount { return a.wordCount > b.wordCount }
                if a.practicedDate != b.practicedDate { return a.practicedDate > b.practicedDate }
                return a.id > b.id
            }
            for dup in sorted.dropFirst() {
                try conn.exec("UPDATE writing_submissions SET attempt_status = 'archived' WHERE id = ?;", dup.id)
            }
        }

        // 4. Backfill speaking_sessions canonical identity & auto-archive duplicates
        struct SpeakingMigRow {
            let id: Int64, practicedDate: String, turnCount: Int, hasReview: Bool, status: String
            let testKey: String, unitKey: String, entityId: String
        }
        var speakingRows: [SpeakingMigRow] = []
        try conn.forEachRow(
            """
            SELECT ss.id, ss.practiced_date, ss.topic_title, ss.part_scope,
                   (SELECT COUNT(*) FROM speaking_turns st WHERE st.session_id = ss.id),
                   COALESCE((SELECT MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)
                                  + MAX(CASE WHEN st.part = 2 THEN 2 ELSE 0 END)
                                  + MAX(CASE WHEN st.part = 3 THEN 4 ELSE 0 END)
                             FROM speaking_turns st WHERE st.session_id = ss.id), 0),
                   CASE WHEN ss.status = 'graded' OR ss.band_overall IS NOT NULL
                             OR TRIM(ss.review_json) NOT IN ('', '{}')
                             OR EXISTS(SELECT 1 FROM speaking_turns st WHERE st.session_id = ss.id
                                       AND TRIM(st.analysis_json) NOT IN ('', '{}'))
                             OR EXISTS(SELECT 1 FROM review_drills rd WHERE rd.speaking_session_id = ss.id)
                        THEN 1 ELSE 0 END,
                   ss.capture_fingerprint, ss.source_url, ss.attempt_status, ss.source_entity_id
            FROM speaking_sessions ss;
            """, cacheable: false
        ) { r in
            let covered = Set(Self.decodePartsMask(r.i(5)))
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: r.str(2), partScope: r.str(3), coveredParts: covered,
                sourceEntityId: r.str(10), sourceUrl: r.str(8), captureFingerprint: r.str(7)
            )
            speakingRows.append(SpeakingMigRow(
                id: r.i64(0), practicedDate: r.str(1), turnCount: r.i(4), hasReview: r.bool(6), status: r.str(9),
                testKey: resolved.canonicalTestKey, unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId
            ))
        }
        var activeSpeakingByCanon: [String: [SpeakingMigRow]] = [:]
        for row in speakingRows {
            try conn.exec(
                "UPDATE speaking_sessions SET canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ? WHERE id = ?;",
                row.testKey, row.unitKey, row.entityId, row.id
            )
            if row.status == "active" && !row.testKey.isEmpty {
                activeSpeakingByCanon["\(row.testKey)|\(row.unitKey)", default: []].append(row)
            }
        }
        for group in activeSpeakingByCanon.values where group.count > 1 {
            let sorted = group.sorted { a, b in
                if a.hasReview != b.hasReview { return a.hasReview }
                if a.turnCount != b.turnCount { return a.turnCount > b.turnCount }
                if a.practicedDate != b.practicedDate { return a.practicedDate > b.practicedDate }
                return a.id > b.id
            }
            for dup in sorted.dropFirst() {
                try conn.exec("UPDATE speaking_sessions SET attempt_status = 'archived' WHERE id = ?;", dup.id)
            }
        }
    }

    private func seedDefaultSettingsUnlocked(on conn: SQLiteConnection) throws {
        let ver = Self.currentSchemaVersionString
        let defaults = [
            ("schema_version", ver), ("return_date", "2027-03-01"), ("stage1_overall", "6.5"),
            ("stage1_min", "6.0"), ("stage2_overall", "7.0"), ("stage2_min", "6.5"), ("active_stage", "1"),
        ]
        try conn.execBatch("INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?);", items: defaults, cacheable: false) {
            bindParams($0, $1.0, $1.1)
        }
        try executeRaw(
            """
            INSERT INTO settings (key, value) VALUES ('schema_version', '\(ver)')
            ON CONFLICT(key) DO UPDATE SET value = '\(ver)';
            """,
            on: conn
        )
    }

    public func databaseChangeToken() -> String {
        cacheLock.withLock {
            if isInMemoryDatabase || inFlightWrites > 0 || inFlightObservabilityWrites > 0 {
                return "me:\(mutationEpoch)|ext:\(externalChangeEpoch)"
            }
            if lastObservedDataVersion != nil, let expected = cachedFileStamp,
               let current = probeExternalFileStampLocked(), current == expected
            {
                return "me:\(mutationEpoch)|ext:\(externalChangeEpoch)"
            }
            guard let probeConn = ensureVersionProbeLocked() else {
                ObsLog.error("databaseChangeToken could not acquire version probe connection.", category: "Database")
                return "me:\(mutationEpoch)|ext:fallback"
            }
            do {
                let stampBefore = probeExternalFileStampLocked()
                guard let dv = try probeConn.queryDataVersion() else {
                    ObsLog.error("databaseChangeToken received nil PRAGMA data_version.", category: "Database")
                    cachedFileStamp = nil
                    return "me:\(mutationEpoch)|ext:fallback"
                }
                if let prev = lastObservedDataVersion, dv != prev {
                    externalChangeEpoch &+= 1
                    invalidateAllCacheLocked()
                }
                lastObservedDataVersion = dv
                cachedFileStamp = stampBefore
                return "me:\(mutationEpoch)|ext:\(externalChangeEpoch)"
            } catch {
                handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "databaseChangeToken probe failed")
                return "me:\(mutationEpoch)|ext:fallback"
            }
        }
    }

    public static func hasExternalChange(from oldToken: String, to newToken: String) -> Bool {
        guard !oldToken.isEmpty else { return false }
        func extSegment(_ token: String) -> String? {
            for part in token.split(separator: "|") where part.hasPrefix("ext:") {
                let value = String(part.dropFirst(4))
                return value == "fallback" ? nil : value
            }
            return nil
        }
        guard let oldExt = extSegment(oldToken), let newExt = extSegment(newToken) else { return true }
        return oldExt != newExt
    }

    public func fetchSettings() throws -> [String: String] {
        try cachedRead(domains: .settings, lookup: { $0.settings }, store: { $0.settings = $1 }, load: fetchSettingsUnlocked(on:))
    }

    private static let dashboardSettingKeys: Set<String> = [
        "schema_version", "return_date", "stage1_overall", "stage1_min", "stage2_overall", "stage2_min", "active_stage",
    ]

    public func updateSetting(key: String, value: String) throws {
        let domains: CacheDomain = Self.dashboardSettingKeys.contains(key) ? [.settings, .dashboard] : .settings
        let sql = """
        INSERT INTO settings (key, value) VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value
        WHERE settings.value != excluded.value;
        """
        try performConditionalWrite(invalidating: domains, invalidateAttachments: false) { conn in
            try conn.exec(sql, key, value)
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    private func fetchSettingsUnlocked(on conn: SQLiteConnection) throws -> [String: String] {
        var map: [String: String] = [:]
        try conn.forEachRow("SELECT key, value FROM settings;") { map[$0.str(0)] = $0.str(1) }
        return map
    }

    private static func assembleCompactParts(maxLogId: Int64, chunks: [[(Int64, CompactPartCounts)]]) -> CompactItemPartsTable {
        var table = CompactItemPartsTable(maxLogId: maxLogId)
        for chunk in chunks { for (lid, c) in chunk { table.set(c, forLogId: lid) } }
        return table
    }

    private func fetchGradedWritingOfficialInputsUnlocked(on conn: SQLiteConnection) throws -> [WritingOfficialInput] {
        let sql = """
        SELECT id, practiced_date, test_name, task_type, band_overall,
               canonical_test_key, canonical_unit_key, source_url, capture_fingerprint
        FROM writing_submissions
        WHERE attempt_status = 'active' AND status = 'graded' AND band_overall IS NOT NULL
        ORDER BY practiced_date ASC, id ASC;
        """
        return try conn.queryRows(sql) { r in
            guard let taskType = WritingTaskType(rawValue: r.str(3)) else { return nil }
            let band = r.dbl(4)
            guard band.isFinite else { return nil }
            return WritingOfficialInput(
                id: r.i64(0), practicedDate: r.str(1), testName: r.str(2), taskType: taskType, bandOverall: band,
                canonicalTestKey: r.str(5), canonicalUnitKey: r.str(6), sourceUrl: r.str(7), captureFingerprint: r.str(8)
            )
        }
    }

    private func fetchGradedSpeakingOfficialInputsUnlocked(on conn: SQLiteConnection) throws -> [SpeakingOfficialInput] {
        let sql = """
        SELECT ss.id, ss.practiced_date, ss.topic_title, ss.part_scope, ss.band_overall,
               COALESCE((SELECT MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)
                              + MAX(CASE WHEN st.part = 2 THEN 2 ELSE 0 END)
                              + MAX(CASE WHEN st.part = 3 THEN 4 ELSE 0 END)
                         FROM speaking_turns st WHERE st.session_id = ss.id), 0),
               ss.canonical_test_key, ss.canonical_unit_key, ss.source_url, ss.capture_fingerprint
        FROM speaking_sessions ss
        WHERE ss.attempt_status = 'active' AND ss.status = 'graded' AND ss.band_overall IS NOT NULL
        ORDER BY ss.practiced_date ASC, ss.id ASC;
        """
        return try conn.queryRows(sql) { r in
            let band = r.dbl(4)
            guard band.isFinite else { return nil }
            return SpeakingOfficialInput(
                id: r.i64(0), practicedDate: r.str(1), topicTitle: r.str(2), partScope: r.str(3), bandOverall: band,
                coveredParts: Set(Self.decodePartsMask(r.i(5))),
                canonicalTestKey: r.str(6), canonicalUnitKey: r.str(7), sourceUrl: r.str(8), captureFingerprint: r.str(9)
            )
        }
    }

    public func fetchObjectiveSet() throws -> [OfficialBandRecord] {
        let domains = CacheDomain.officialRecordsReadDomains
        switch checkCache(domains: domains, { $0.officialBandRecords }) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            func load(parallel: Bool, on conn0: SQLiteConnection) throws -> ([OfficialBandRecord], Bool) {
                let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: 0, compactParts: nil, dashboardMode: false, on: conn0)
                var logs = thin.logs
                let parts: CompactItemPartsTable
                if !logs.isEmpty {
                    if logs.count <= 24 {
                        parts = try fetchCompactItemPartsForLogsUnlocked(
                            logIds: logs.map(\.id), maxLogId: thin.maxLogId, on: conn0
                        )
                    } else {
                        let extra = (parallel && thin.maxLogId >= 100) ? acquireExtraReadSlots(maxExtra: 2) : []
                        if !extra.isEmpty {
                            let cuts: [Int64] = extra.count == 2
                                ? [thin.maxLogId / 3, thin.maxLogId - (thin.maxLogId / 3)] : [thin.maxLogId / 2]
                            let chunks = try runParallelReadSlices(
                                extraSlots: extra,
                                local: { try fetchCompactItemPartsRangeUnlocked(minExclusive: nil, maxInclusive: cuts[0], on: conn0) },
                                remote: { i, conn in
                                    try self.fetchCompactItemPartsRangeUnlocked(
                                        minExclusive: cuts[i], maxInclusive: i + 1 < cuts.count ? cuts[i + 1] : nil, on: conn
                                    )
                                }
                            )
                            parts = chunks.map { Self.assembleCompactParts(maxLogId: thin.maxLogId, chunks: $0) } ?? .empty
                        } else {
                            parts = try fetchCompactItemPartsTableUnlocked(maxLogId: thin.maxLogId, on: conn0)
                        }
                    }
                    Self.backfillZeroTotalQuestions(&logs, from: parts)
                } else {
                    parts = .empty
                }
                let writingInputs = try fetchGradedWritingOfficialInputsUnlocked(on: conn0)
                let speakingInputs = try fetchGradedSpeakingOfficialInputsUnlocked(on: conn0)
                return (
                    try ObjectiveSetAssembler.resolveOfficialRecords(
                        logs: logs, compactItemParts: parts,
                        writingSubmissions: writingInputs, speakingSessions: speakingInputs
                    ),
                    !logs.isEmpty || !writingInputs.isEmpty || !speakingInputs.isEmpty
                )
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
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            items = cItems
            materials = cMats
        } else {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
            let loaded = try performReadTx { conn in
                (try state.value?.0 ?? fetchQuestionItemsUnlocked(logId: logId, on: conn),
                 try state.value?.1 ?? fetchPracticeMaterialsUnlocked(logId: logId, on: conn))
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
            recoveredGroups: ObjectiveMaterialNormalizer.recoverGroups(for: items, existingMaterials: materials)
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
            ReadCache.insertBounded(snapshot, forKey: dayKey, into: &cache.dashboardCoreSnapshots, limit: ReadCache.maxDashboardEntries)
            if !domainInFlight.hasAny(in: .settings) && domainEpochs.matches(readEpochs, for: .settings) { cache.settings = settings }
            cache.officialBandRecords = officialRecords
            cache.dashboardDiagnostics = snapshot.diagnostics
            cache.pendingRawCaptureCount = snapshot.pendingCaptureCount
        }
    }

    private struct WritingClosedLoopRow: Sendable {
        let id: Int64, practicedDate: String, taskType: WritingTaskType, testName: String, promptText: String
        let status: WritingStatus, hasReviewJSON: Bool, isMock: Bool
        let canonicalTestKey: String, sourceEntityId: String, sourceUrl: String, captureFingerprint: String
    }
    private struct SpeakingClosedLoopRow: Sendable {
        let id: Int64, practicedDate: String, topicTitle: String, partScope: String, status: SpeakingStatus, hasReviewJSON: Bool
        let hasBandOverall: Bool, canonicalTestKey: String, sourceEntityId: String, sourceUrl: String, captureFingerprint: String
    }
    private struct ReviewDrillCountsByTarget: Sendable {
        var byLog: [Int64: (total: Int, passed: Int, submitted: Int)] = [:]
        var byWriting: [Int64: (total: Int, passed: Int, submitted: Int)] = [:]
        var bySpeaking: [Int64: (total: Int, passed: Int, submitted: Int)] = [:]
    }
    private struct SpeakingTurnClosedLoopInfo: Sendable {
        var turnPartsBySession: [Int64: Set<Int>] = [:], analyzedSessions: Set<Int64> = []
    }
    private struct DashboardClosedLoopInputs: Sendable {
        let writingRows: [WritingClosedLoopRow], speakingRows: [SpeakingClosedLoopRow]
        let speakingTurnInfo: SpeakingTurnClosedLoopInfo, drillCounts: ReviewDrillCountsByTarget
        let clipLoop: DashboardClipLoopSummary, pendingCaptureCount: Int
    }
    private struct DashboardAuxBundle: Sendable {
        let settingsMap: [String: String]
        let writing: (criteria: WritingCriteriaAverage, tasks: [WritingTaskAverageStat], rows: [WritingClosedLoopRow], officialInputs: [WritingOfficialInput])
        let speaking: (criteria: SpeakingCriteriaAverage, recent: [SpeakingScorePoint], rows: [SpeakingClosedLoopRow], officialInputs: [SpeakingOfficialInput])
        let speakingTurnInfo: SpeakingTurnClosedLoopInfo, drillCounts: ReviewDrillCountsByTarget
        let clipLoop: DashboardClipLoopSummary?, pendingCount: Int
    }

    private func fetchDashboardAuxUnlocked(now: Date, includeClipLoop: Bool, on conn: SQLiteConnection) throws -> DashboardAuxBundle {
        DashboardAuxBundle(
            settingsMap: try fetchSettingsUnlocked(on: conn),
            writing: try fetchWritingDiagnosticsAndRowsUnlocked(includeRows: true, on: conn),
            speaking: try fetchSpeakingDiagnosticsAndRowsUnlocked(limit: 5, includeRows: true, on: conn),
            speakingTurnInfo: try fetchSpeakingTurnClosedLoopInfoUnlocked(on: conn),
            drillCounts: try fetchReviewDrillCountsByTargetUnlocked(on: conn),
            clipLoop: includeClipLoop ? try fetchDashboardClipLoopSummaryUnlocked(now: now, on: conn) : nil,
            pendingCount: try countPendingRawCapturesUnlocked(on: conn)
        )
    }

    private func buildDashboardBundle(
        settingsMap: [String: String], chronologicalLogs: [PracticeLog], compactParts: CompactItemPartsTable,
        writingOfficialInputs: [WritingOfficialInput], speakingOfficialInputs: [SpeakingOfficialInput],
        errorAcc: ObjectiveErrorAccumulator, writing: (WritingCriteriaAverage, [WritingTaskAverageStat]),
        speaking: (SpeakingCriteriaAverage, [SpeakingScorePoint]),
        closedLoopInputs: DashboardClosedLoopInputs?, now: Date
    ) throws -> (snapshot: DashboardSnapshot, records: [OfficialBandRecord]) {
        let config = TargetConfig(settingsMap: settingsMap)
        let (records, overall, trendPoints) = try computeDashboardOfficialScores(
            chronologicalLogs: chronologicalLogs, compactParts: compactParts,
            writingOfficialInputs: writingOfficialInputs, speakingOfficialInputs: speakingOfficialInputs, now: now
        )
        let errors = Self.finalizeObjectiveErrorBreakdowns(errorAcc, limit: 4)
        let listeningParts = Self.computeSectionAccuracies(
            from: chronologicalLogs, compactParts: compactParts, skill: .listening,
            partRange: 1...4, defaultSectionTotals: [1: 10, 2: 10, 3: 10, 4: 10]
        )
        let readingPassages = Self.computeSectionAccuracies(
            from: chronologicalLogs, compactParts: compactParts, skill: .reading,
            partRange: 1...3, defaultSectionTotals: [1: 13, 2: 13, 3: 14]
        )
        let weakest = Self.resolveWeakestSkill(
            averages: overall.skills, stageMinFloor: config.currentMinTarget,
            listeningHasData: !errors.listening.isEmpty || listeningParts.contains { $0.totalCount > 0 },
            readingHasData: !errors.reading.isEmpty || readingPassages.contains { $0.totalCount > 0 },
            writingHasData: writing.0.hasData || writing.1.contains { $0.count > 0 },
            speakingHasData: speaking.0.hasData || !speaking.1.isEmpty
        )
        let diag = DashboardDiagnostics(
            weakestSkill: weakest, listeningErrors: errors.listening, listeningParts: listeningParts,
            readingErrors: errors.reading, readingPassages: readingPassages,
            writingCriteria: writing.0, writingTasks: writing.1, speakingCriteria: speaking.0, recentSpeaking: speaking.1
        )
        let closedLoop = closedLoopInputs.map {
            Self.buildDashboardClosedLoopSummary(
                chronologicalLogs: chronologicalLogs, compactParts: compactParts,
                errorAcc: errorAcc, inputs: $0, now: now
            )
        } ?? .empty
        let snap = DashboardSnapshot(
            config: config, countdownDays: config.countdownDaysLocal(from: now), overallResult: overall,
            trendPoints: trendPoints, diagnostics: diag, closedLoop: closedLoop
        )
        return (snap, records)
    }

    private func fetchSpeakingTurnClosedLoopInfoUnlocked(on conn: SQLiteConnection) throws -> SpeakingTurnClosedLoopInfo {
        var info = SpeakingTurnClosedLoopInfo()
        let sql = """
        SELECT session_id, part,
               MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END)
        FROM speaking_turns
        GROUP BY session_id, part;
        """
        try conn.forEachRow(sql) { r in
            let sid = r.i64(0)
            let part = r.i(1)
            if (1...3).contains(part) { info.turnPartsBySession[sid, default: []].insert(part) }
            if r.bool(2) { info.analyzedSessions.insert(sid) }
        }
        return info
    }

    private func fetchReviewDrillCountsByTargetUnlocked(on conn: SQLiteConnection) throws -> ReviewDrillCountsByTarget {
        var counts = ReviewDrillCountsByTarget()
        let sql = """
        SELECT skill, log_id, writing_submission_id, speaking_session_id,
               COUNT(*),
               COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0)
        FROM review_drills
        GROUP BY skill, log_id, writing_submission_id, speaking_session_id;
        """
        try conn.forEachRow(sql) { r in
            let total = r.i(4)
            let passed = r.i(5)
            let submitted = r.i(6)
            if let lid = r.optI64(1) {
                let prev = counts.byLog[lid] ?? (0, 0, 0)
                counts.byLog[lid] = (prev.total + total, prev.passed + passed, prev.submitted + submitted)
            } else if let wid = r.optI64(2) {
                let prev = counts.byWriting[wid] ?? (0, 0, 0)
                counts.byWriting[wid] = (prev.total + total, prev.passed + passed, prev.submitted + submitted)
            } else if let sid = r.optI64(3) {
                let prev = counts.bySpeaking[sid] ?? (0, 0, 0)
                counts.bySpeaking[sid] = (prev.total + total, prev.passed + passed, prev.submitted + submitted)
            }
        }
        return counts
    }

    private static let clipLoopSummarySQL = """
    SELECT is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at FROM study_clips;
    """

    private func fetchDashboardClipLoopSummaryUnlocked(
        now: Date, on conn: SQLiteConnection
    ) throws -> DashboardClipLoopSummary {
        guard let nowDay = StudyClipConsolidationEngine.currentLocalGregorianCivilDay(for: now) else {
            let cal = Calendar.current
            let projs = try conn.queryRows(Self.clipLoopSummarySQL) { r in
                StudyClipLoopProjection(
                    isMastered: r.bool(0), recallStreak: r.i(1),
                    lastRecalledAt: r.optStr(2), masteredAt: r.optStr(3), updatedAt: r.str(4)
                )
            }
            return StudyClipConsolidationEngine.computeLoopSummary(from: projs, now: now, calendar: cal)
        }
        var total = 0
        var mastered = 0
        var unmastered = 0
        var readyDue = 0
        @inline(__always) func elapsedFromCol(_ stmt: OpaquePointer, _ col: Int32) -> Int? {
            guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
            let len = Int(sqlite3_column_bytes(stmt, col))
            return StudyClipConsolidationEngine.parseLocalGregorianCivilDay(utf8: ptr, count: len)
                .map { max(0, nowDay - $0) }
        }
        try conn.forEachRow(Self.clipLoopSummarySQL) { r in
            total += 1
            if r.bool(0) {
                mastered += 1
                let el = elapsedFromCol(r.stmt, 2) ?? elapsedFromCol(r.stmt, 3) ?? elapsedFromCol(r.stmt, 4)
                if let el, el >= StudyClipConsolidationEngine.longTermSpotCheckDays { readyDue += 1 }
            } else {
                unmastered += 1
                let streak = r.i(1)
                if streak <= 0 {
                    readyDue += 1
                } else {
                    let required = (streak == 1 ? 2 : 7)
                    let col: Int32 = sqlite3_column_type(r.stmt, 2) != SQLITE_NULL ? 2 : 4
                    let el = elapsedFromCol(r.stmt, col)
                    if el == nil || (el ?? 0) >= required { readyDue += 1 }
                }
            }
        }
        return DashboardClipLoopSummary(
            readyDueCount: readyDue, unmasteredCount: unmastered, masteredCount: mastered, totalCount: total
        )
    }

    private static func buildDashboardClosedLoopSummary(
        chronologicalLogs: [PracticeLog], compactParts: CompactItemPartsTable,
        errorAcc: ObjectiveErrorAccumulator, inputs: DashboardClosedLoopInputs, now: Date
    ) -> DashboardClosedLoopSummary {
        struct PendingMember {
            let skill: Skill, recordId: Int64, practicedDate: String, unitSortOrder: Int, sectionPart: Int?
            let fallbackTitle: String, drillPassed: Int, drillTotal: Int, drillSubmitted: Int
            let pendingKind: DashboardPendingReviewKind?
        }
        struct PendingGroupKey: Hashable { let skill: Skill, groupId: String }
        struct PendingGroupBucket { let skill: Skill, groupId: String, title: String; var members: [PendingMember] = [] }
        struct SkillVolumeAcc {
            var named: [String: UInt8] = [:], complete = 0, standalone = 0
            mutating func record(groupId: String?, mask: UInt8, required: UInt8, forceComplete: Bool = false) {
                if let gid = groupId { named[gid, default: 0] |= mask }
                else if forceComplete || (mask & required) == required { complete += 1 }
                else { standalone += 1 }
            }
            func finish(skill: Skill, required: UInt8) -> DashboardSkillPracticeVolume {
                var c = complete, ip = 0
                for m in named.values { if (m & required) == required { c += 1 } else { ip += 1 } }
                return DashboardSkillPracticeVolume(skill: skill, completeTestCount: c, inProgressTestCount: ip, standaloneCount: standalone)
            }
        }
        struct WritingVolumeAcc {
            var named: [String: (practice: UInt8, mock: UInt8)] = [:]
            var standalone = 0
            mutating func record(groupId: String?, taskType: WritingTaskType, isMock: Bool) {
                let bit: UInt8 = (taskType == .task1) ? 0b01 : 0b10
                if let gid = groupId {
                    var slot = named[gid] ?? (0, 0)
                    if isMock { slot.mock |= bit } else { slot.practice |= bit }
                    named[gid] = slot
                } else {
                    standalone += 1
                }
            }
            func finish() -> DashboardSkillPracticeVolume {
                var c = 0, ip = 0
                for slot in named.values {
                    if (slot.mock & 0b11) == 0b11 || (slot.practice & 0b11) == 0b11 { c += 1 } else { ip += 1 }
                }
                return DashboardSkillPracticeVolume(skill: .writing, completeTestCount: c, inProgressTestCount: ip, standaloneCount: standalone)
            }
        }
        @inline(__always) func resolvePendingKind(
            drill: (total: Int, passed: Int, submitted: Int), isGraded: Bool
        ) -> DashboardPendingReviewKind? {
            if drill.total > 0 { return drill.passed == drill.total ? nil : .pendingDrills }
            return isGraded ? .missingDrills : .pendingGrading
        }

        var lVol = SkillVolumeAcc(), rVol = SkillVolumeAcc(), wVol = WritingVolumeAcc(), sVol = SkillVolumeAcc()
        var pendingGroups: [PendingGroupKey: PendingGroupBucket] = [:], standalonePending: [PendingMember] = []

        func addPending(
            skill: Skill, recordId: Int64, practicedDate: String, unitSortOrder: Int, sectionPart: Int?,
            fallbackTitle: String, groupId: String?, groupTitle: String?,
            drill: (total: Int, passed: Int, submitted: Int), pendingKind: DashboardPendingReviewKind?
        ) {
            let m = PendingMember(
                skill: skill, recordId: recordId, practicedDate: practicedDate, unitSortOrder: unitSortOrder,
                sectionPart: sectionPart, fallbackTitle: fallbackTitle,
                drillPassed: drill.passed, drillTotal: drill.total, drillSubmitted: drill.submitted, pendingKind: pendingKind
            )
            if let groupId, let groupTitle {
                let key = PendingGroupKey(skill: skill, groupId: groupId)
                var bucket = pendingGroups[key] ?? PendingGroupBucket(skill: skill, groupId: groupId, title: groupTitle)
                bucket.members.append(m)
                pendingGroups[key] = bucket
            } else if pendingKind != nil {
                standalonePending.append(m)
            }
        }

        for log in chronologicalLogs where log.skill == .listening || log.skill == .reading {
            let skill = log.skill, requiredRange = (skill == .listening) ? 1...4 : 1...3
            let requiredMask: UInt8 = (skill == .listening) ? 0b1111 : 0b0111
            let compact = compactParts.counts(forLogId: log.id)
            let covered = compact?.coveredParts ?? Set(log.coveredParts)
            let info = ReviewRecordHierarchy.objectiveTestGroupInfo(
                testName: log.testName, skill: skill, totalQuestions: log.totalQuestions, coveredParts: covered,
                sourceEntityId: log.sourceEntityId, sourceUrl: log.sourceUrl, captureFingerprint: log.captureFingerprint
            )
            var coveredMask: UInt8 = !log.isSingleSectionDrill ? requiredMask : 0
            if log.isSingleSectionDrill {
                if let compact, compact.mask != 0 {
                    for p in requiredRange where (compact.performance(forPart: p)?.totalCount ?? 0) > 0 { coveredMask |= UInt8(1 << (p - 1)) }
                }
                if coveredMask == 0, let sp = info.sectionPart, requiredRange.contains(sp) {
                    coveredMask |= UInt8(1 << (sp - 1))
                }
            }
            if skill == .listening {
                lVol.record(groupId: info.groupId, mask: coveredMask, required: requiredMask, forceComplete: !log.isSingleSectionDrill)
            } else {
                rVol.record(groupId: info.groupId, mask: coveredMask, required: requiredMask, forceComplete: !log.isSingleSectionDrill)
            }
            let drill = inputs.drillCounts.byLog[log.id] ?? (0, 0, 0), wrong = errorAcc.wrongOrGuessedByLog[log.id] ?? 0
            let reviewed = (errorAcc.agyTypedByLog[log.id] ?? 0) > 0 || errorAcc.extraReviewedLogIds.contains(log.id)
            addPending(
                skill: skill, recordId: log.id, practicedDate: log.practicedDate, unitSortOrder: info.unitSortOrder,
                sectionPart: info.sectionPart.flatMap { requiredRange.contains($0) ? $0 : nil },
                fallbackTitle: info.fallbackTitle, groupId: info.groupId, groupTitle: info.groupTitle, drill: drill,
                pendingKind: (drill.total == 0 && wrong == 0) ? nil : resolvePendingKind(drill: drill, isGraded: reviewed)
            )
        }

        for row in inputs.writingRows {
            let info = ReviewRecordHierarchy.writingTestGroupInfo(
                reconciledTestName: row.testName, taskType: row.taskType, promptText: row.promptText,
                isMock: row.isMock, sourceEntityId: row.sourceEntityId, sourceUrl: row.sourceUrl, captureFingerprint: row.captureFingerprint
            )
            wVol.record(groupId: info.groupId, taskType: row.taskType, isMock: row.isMock)
            let drill = inputs.drillCounts.byWriting[row.id] ?? (0, 0, 0)
            addPending(
                skill: .writing, recordId: row.id, practicedDate: row.practicedDate, unitSortOrder: info.unitSortOrder,
                sectionPart: nil, fallbackTitle: info.fallbackTitle, groupId: info.groupId, groupTitle: info.groupTitle,
                drill: drill, pendingKind: resolvePendingKind(drill: drill, isGraded: row.status == .graded || row.hasReviewJSON || drill.total > 0)
            )
        }

        for row in inputs.speakingRows {
            let turnParts = inputs.speakingTurnInfo.turnPartsBySession[row.id] ?? []
            let (info, parsedSlots) = ReviewRecordHierarchy.speakingTestGroupInfo(
                topicTitle: row.topicTitle, partScope: row.partScope, coveredParts: turnParts,
                sourceEntityId: row.sourceEntityId, sourceUrl: row.sourceUrl, captureFingerprint: row.captureFingerprint
            )
            let coveredSlots: Set<Int>
            if !parsedSlots.isEmpty || !turnParts.isEmpty {
                coveredSlots = parsedSlots.union(turnParts)
            } else if row.status == .graded && row.hasBandOverall && row.partScope.trimmed.isEmpty {
                // Legacy manual full-band speaking entry with 0 turns and empty part_scope
                coveredSlots = [1, 2, 3]
            } else {
                coveredSlots = []
            }
            var coveredMask: UInt8 = 0
            for p in 1...3 where coveredSlots.contains(p) { coveredMask |= UInt8(1 << (p - 1)) }
            sVol.record(groupId: info.groupId, mask: coveredMask, required: 0b111)
            let drill = inputs.drillCounts.bySpeaking[row.id] ?? (0, 0, 0)
            let isGraded = row.status == .graded || row.hasReviewJSON || inputs.speakingTurnInfo.analyzedSessions.contains(row.id) || drill.total > 0
            addPending(
                skill: .speaking, recordId: row.id, practicedDate: row.practicedDate, unitSortOrder: info.unitSortOrder,
                sectionPart: nil, fallbackTitle: info.fallbackTitle, groupId: info.groupId, groupTitle: info.groupTitle,
                drill: drill, pendingKind: resolvePendingKind(drill: drill, isGraded: isGraded)
            )
        }

        let bySkill = [
            lVol.finish(skill: .listening, required: 0b1111), rVol.finish(skill: .reading, required: 0b0111),
            wVol.finish(), sVol.finish(skill: .speaking, required: 0b0111),
        ]
        let volume = DashboardPracticeVolume(totalCompleteTests: bySkill.reduce(0) { $0 + $1.completeTestCount }, bySkill: bySkill)

        @inline(__always) func kindRank(_ k: DashboardPendingReviewKind) -> Int {
            k == .pendingDrills ? 0 : (k == .pendingGrading ? 1 : 2)
        }
        @inline(__always) func skillOrder(_ s: Skill) -> Int {
            switch s { case .listening: return 0; case .reading: return 1; case .writing: return 2; case .speaking: return 3 }
        }

        var sortablePending: [(item: DashboardPendingReviewItem, latestRecordId: Int64)] = []
        sortablePending.reserveCapacity(pendingGroups.count + standalonePending.count)

        for bucket in pendingGroups.values {
            let pendingMembers = bucket.members.filter { $0.pendingKind != nil }.sorted { l, r in
                if l.unitSortOrder != r.unitSortOrder { return l.unitSortOrder < r.unitSortOrder }
                if l.practicedDate != r.practicedDate { return l.practicedDate > r.practicedDate }
                return l.recordId > r.recordId
            }
            guard !pendingMembers.isEmpty,
                  let winningKind = pendingMembers.compactMap(\.pendingKind).min(by: { kindRank($0) < kindRank($1) }),
                  let target = pendingMembers.first(where: { $0.pendingKind == winningKind })
            else { continue }
            var passed = 0, total = 0, submitted = 0, latestDate = target.practicedDate, latestId = target.recordId
            for m in bucket.members {
                passed += m.drillPassed; total += m.drillTotal; submitted += m.drillSubmitted
                if m.practicedDate > latestDate || (m.practicedDate == latestDate && m.recordId > latestId) {
                    latestDate = m.practicedDate; latestId = m.recordId
                }
            }
            sortablePending.append((DashboardPendingReviewItem(
                id: "\(bucket.skill.rawValue)::\(bucket.groupId)", skill: bucket.skill, title: bucket.title, kind: winningKind,
                passedDrillCount: passed, totalDrillCount: total, submittedDrillCount: submitted,
                pendingUnitCount: pendingMembers.count, totalUnitCount: bucket.members.count,
                latestPracticedDate: latestDate, targetRecordId: target.recordId, targetPreferredPart: target.sectionPart
            ), latestId))
        }

        for m in standalonePending {
            guard let kind = m.pendingKind else { continue }
            sortablePending.append((DashboardPendingReviewItem(
                id: "\(m.skill.rawValue)::record:\(m.recordId)", skill: m.skill, title: m.fallbackTitle, kind: kind,
                passedDrillCount: m.drillPassed, totalDrillCount: m.drillTotal, submittedDrillCount: m.drillSubmitted,
                pendingUnitCount: 1, totalUnitCount: 1, latestPracticedDate: m.practicedDate,
                targetRecordId: m.recordId, targetPreferredPart: m.sectionPart
            ), m.recordId))
        }

        sortablePending.sort { l, r in
            let lr = kindRank(l.item.kind), rr = kindRank(r.item.kind)
            if lr != rr { return lr < rr }
            if l.item.latestPracticedDate != r.item.latestPracticedDate { return l.item.latestPracticedDate > r.item.latestPracticedDate }
            if l.latestRecordId != r.latestRecordId { return l.latestRecordId > r.latestRecordId }
            let ls = skillOrder(l.item.skill), rs = skillOrder(r.item.skill)
            return ls != rs ? ls < rs : l.item.id < r.item.id
        }

        return DashboardClosedLoopSummary(
            practiceVolume: volume, pendingReviews: sortablePending.map(\.item),
            pendingCaptureCount: inputs.pendingCaptureCount, clipLoop: inputs.clipLoop
        )
    }

    private func loadDashboardSerialUnlocked(
        now: Date, includeClosedLoop: Bool, on conn: SQLiteConnection
    ) throws -> (snapshot: DashboardSnapshot, settings: [String: String], records: [OfficialBandRecord]) {
        let maxLogId = (try? conn.queryInt64(Self.maxPracticeLogIdSQL)) ?? 0
        let compactParts = try fetchCompactItemPartsTableUnlocked(maxLogId: maxLogId, on: conn)
        let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: maxLogId, compactParts: compactParts, dashboardMode: true, on: conn)
        let errorAcc = try accumulateObjectiveErrorCountsUnlocked(minExclusive: nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn)
        if includeClosedLoop {
            let aux = try fetchDashboardAuxUnlocked(now: now, includeClipLoop: true, on: conn)
            let closedLoopInputs = DashboardClosedLoopInputs(
                writingRows: aux.writing.rows, speakingRows: aux.speaking.rows,
                speakingTurnInfo: aux.speakingTurnInfo, drillCounts: aux.drillCounts,
                clipLoop: aux.clipLoop ?? .empty, pendingCaptureCount: aux.pendingCount
            )
            let built = try buildDashboardBundle(
                settingsMap: aux.settingsMap, chronologicalLogs: thin.logs, compactParts: compactParts,
                writingOfficialInputs: aux.writing.officialInputs, speakingOfficialInputs: aux.speaking.officialInputs,
                errorAcc: errorAcc, writing: (aux.writing.criteria, aux.writing.tasks),
                speaking: (aux.speaking.criteria, aux.speaking.recent),
                closedLoopInputs: closedLoopInputs, now: now
            )
            return (built.snapshot, aux.settingsMap, built.records)
        }
        let settingsMap = try fetchSettingsUnlocked(on: conn)
        let writing = try fetchWritingDiagnosticsAndRowsUnlocked(includeRows: false, on: conn)
        let speaking = try fetchSpeakingDiagnosticsAndRowsUnlocked(limit: 5, includeRows: false, on: conn)
        let built = try buildDashboardBundle(
            settingsMap: settingsMap, chronologicalLogs: thin.logs, compactParts: compactParts,
            writingOfficialInputs: writing.officialInputs, speakingOfficialInputs: speaking.officialInputs,
            errorAcc: errorAcc, writing: (writing.criteria, writing.tasks),
            speaking: (speaking.criteria, speaking.recent),
            closedLoopInputs: nil, now: now
        )
        return (built.snapshot, settingsMap, built.records)
    }

    public func fetchDashboardSnapshot(now: Date = Date()) throws -> DashboardSnapshot {
        let dayKey = Self.localDayBucket(for: now)
        let domains = CacheDomain.dashboardReadDomains
        let coreDomains = CacheDomain.dashboardCoreReadDomains
        let (fullHit, coreHit, readEpochs, canCache, canCacheCore) = cacheLock.withLock {
            () -> (DashboardSnapshot?, DashboardSnapshot?, DomainEpochs, Bool, Bool) in
            _ = refreshExternalDataVersionLocked()
            let fullBlocked = domainInFlight.hasAny(in: domains)
            let coreBlocked = domainInFlight.hasAny(in: coreDomains)
            return (
                fullBlocked ? nil : readCache.dashboardSnapshots[dayKey],
                coreBlocked ? nil : readCache.dashboardCoreSnapshots[dayKey],
                domainEpochs,
                !fullBlocked,
                !coreBlocked
            )
        }
        if let hit = fullHit {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return hit
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
        if let core = coreHit {
            let clipLoop = try performRead { try fetchDashboardClipLoopSummaryUnlocked(now: now, on: $0) }
            let merged = DashboardSnapshot(
                config: core.config, countdownDays: core.countdownDays,
                overallResult: core.overallResult, trendPoints: core.trendPoints,
                diagnostics: core.diagnostics,
                closedLoop: DashboardClosedLoopSummary(
                    practiceVolume: core.closedLoop.practiceVolume,
                    pendingReviews: core.closedLoop.pendingReviews,
                    pendingCaptureCount: core.closedLoop.pendingCaptureCount,
                    clipLoop: clipLoop
                )
            )
            if canCache {
                commitCache(domains: domains, readEpochs: readEpochs) { cache in
                    ReadCache.insertBounded(merged, forKey: dayKey, into: &cache.dashboardSnapshots, limit: ReadCache.maxDashboardEntries)
                }
            }
            return merged
        }
        if canCache && !isInMemoryDatabase,
           let parallel = try fetchDashboardSnapshotParallelIfEligible(
               now: now, dayKey: dayKey, domains: domains, readEpochs: readEpochs
           )
        {
            return parallel
        }
        let payload = try performReadTx { try loadDashboardSerialUnlocked(now: now, includeClosedLoop: true, on: $0) }
        if canCache {
            commitDashboardCache(
                snapshot: payload.snapshot, settings: payload.settings, officialRecords: payload.records,
                dayKey: dayKey, domains: domains, readEpochs: readEpochs
            )
        } else if canCacheCore {
            commitCache(domains: coreDomains, readEpochs: readEpochs) { cache in
                ReadCache.insertBounded(payload.snapshot, forKey: dayKey, into: &cache.dashboardCoreSnapshots, limit: ReadCache.maxDashboardEntries)
                if !domainInFlight.hasAny(in: .settings) && domainEpochs.matches(readEpochs, for: .settings) { cache.settings = payload.settings }
                cache.officialBandRecords = payload.records
                cache.dashboardDiagnostics = payload.snapshot.diagnostics
                cache.pendingRawCaptureCount = payload.snapshot.pendingCaptureCount
            }
        }
        return payload.snapshot
    }

    private func fetchDashboardSnapshotParallelIfEligible(
        now: Date, dayKey: Int, domains: CacheDomain, readEpochs: DomainEpochs
    ) throws -> DashboardSnapshot? {
        try performRead { conn0 -> DashboardSnapshot? in
            let maxLogId = (try? conn0.queryInt64(Self.maxPracticeLogIdSQL)) ?? 0
            let slots = maxLogId >= 30 ? acquireExtraReadSlots(maxExtra: 3) : []
            if slots.isEmpty {
                let payload = try inReadTransaction(on: conn0) { try loadDashboardSerialUnlocked(now: now, includeClosedLoop: true, on: conn0) }
                commitDashboardCache(
                    snapshot: payload.snapshot, settings: payload.settings, officialRecords: payload.records,
                    dayKey: dayKey, domains: domains, readEpochs: readEpochs
                )
                return payload.snapshot
            }
            let group = DispatchGroup()
            let partsBox = dispatchReadSlot(slots[0], group: group) { conn in
                try self.fetchCompactItemPartsTableUnlocked(maxLogId: maxLogId, on: conn)
            }
            let auxSlot: ReadPoolSlot? = slots.count >= 2 ? slots[1] : nil
            let clipSlot: ReadPoolSlot? = slots.count >= 3 ? slots[2] : nil
            let clipBox = clipSlot.map { slot in
                dispatchReadSlot(slot, group: group) { conn in
                    try self.fetchDashboardClipLoopSummaryUnlocked(now: now, on: conn)
                }
            }
            let auxBox = auxSlot.map { slot in
                dispatchReadSlot(slot, group: group) { conn in
                    try self.inReadTransaction(on: conn) { try self.fetchDashboardAuxUnlocked(now: now, includeClipLoop: clipSlot == nil, on: conn) }
                }
            }
            let conn0Outcome = Result {
                try inReadTransaction(on: conn0) {
                    let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: maxLogId, compactParts: nil, dashboardMode: true, on: conn0)
                    let errorAcc = try accumulateObjectiveErrorCountsUnlocked(minExclusive: nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn0)
                    let inlineAux = auxSlot == nil ? try fetchDashboardAuxUnlocked(now: now, includeClipLoop: true, on: conn0) : nil
                    return (thin: thin, errorAcc: errorAcc, aux: inlineAux)
                }
            }
            group.wait()

            let main = try conn0Outcome.get()
            guard let compactParts = try partsBox.value?.get(),
                  let aux = try auxBox?.value?.get() ?? main.aux,
                  let clipLoop = try clipBox?.value?.get() ?? aux.clipLoop
            else { return nil }

            var logs = main.thin.logs
            Self.backfillZeroTotalQuestions(&logs, from: compactParts)
            let closedLoopInputs = DashboardClosedLoopInputs(
                writingRows: aux.writing.rows, speakingRows: aux.speaking.rows,
                speakingTurnInfo: aux.speakingTurnInfo, drillCounts: aux.drillCounts,
                clipLoop: clipLoop, pendingCaptureCount: aux.pendingCount
            )
            let built = try buildDashboardBundle(
                settingsMap: aux.settingsMap, chronologicalLogs: logs, compactParts: compactParts,
                writingOfficialInputs: aux.writing.officialInputs, speakingOfficialInputs: aux.speaking.officialInputs,
                errorAcc: main.errorAcc, writing: (aux.writing.criteria, aux.writing.tasks),
                speaking: (aux.speaking.criteria, aux.speaking.recent),
                closedLoopInputs: closedLoopInputs, now: now
            )
            return commitDashboardCache(
                snapshot: built.snapshot, settings: aux.settingsMap, officialRecords: built.records,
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
                    try loadDashboardSerialUnlocked(now: Date(), includeClosedLoop: false, on: conn).snapshot.diagnostics
                }
            }
        )
    }

    private func computeDashboardOfficialScores(
        chronologicalLogs: [PracticeLog], compactParts: CompactItemPartsTable,
        writingOfficialInputs: [WritingOfficialInput], speakingOfficialInputs: [SpeakingOfficialInput], now: Date
    ) throws -> (officialRecords: [OfficialBandRecord], overall: DashboardOverallResult, trendPoints: [SkillTrendPoint]) {
        let officialRecords = try ObjectiveSetAssembler.resolveOfficialRecords(
            logs: chronologicalLogs, compactItemParts: compactParts,
            writingSubmissions: writingOfficialInputs, speakingSessions: speakingOfficialInputs
        )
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

    private static let itemPartBaseSQL = "SELECT log_id, part, COUNT(*), SUM(is_correct) FROM question_items"
    private static let itemPartPerformancesSQL = "\(itemPartBaseSQL) GROUP BY log_id, part;"
    private static let itemPartPerformancesLowerSQL = "\(itemPartBaseSQL) WHERE log_id <= ? GROUP BY log_id, part;"
    private static let itemPartPerformancesMidSQL = "\(itemPartBaseSQL) WHERE log_id > ? AND log_id <= ? GROUP BY log_id, part;"
    private static let itemPartPerformancesUpperSQL = "\(itemPartBaseSQL) WHERE log_id > ? GROUP BY log_id, part;"
    private static let itemPartForSingleLogSQL = "SELECT part, COUNT(*), SUM(is_correct) FROM question_items WHERE log_id = ? GROUP BY part;"

    private func fetchCompactItemPartsForLogsUnlocked(
        logIds: [Int64], maxLogId: Int64, on conn: SQLiteConnection
    ) throws -> CompactItemPartsTable {
        var table = CompactItemPartsTable(maxLogId: maxLogId)
        try conn.withStatement(Self.itemPartForSingleLogSQL) { stmt in
            let r = SQLiteRow(stmt: stmt)
            for lid in logIds {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindParams(stmt, lid)
                var counts = CompactPartCounts()
                while true {
                    let rc = Self.stepWithRetry(stmt, owner: self, sql: Self.itemPartForSingleLogSQL)
                    if rc == SQLITE_ROW { counts.add(part: r.i(0), correct: r.i(2), total: r.i(1)) }
                    else if rc == SQLITE_DONE { break }
                    else {
                        throw DatabaseError.executionFailed(
                            sql: Self.itemPartForSingleLogSQL, message: conn.lastErrorMessage(), extendedCode: conn.lastExtendedErrorCode()
                        )
                    }
                }
                if !counts.isEmpty { table.set(counts, forLogId: lid) }
            }
        }
        return table
    }

    private func fetchCompactItemPartsTableUnlocked(maxLogId: Int64, on conn: SQLiteConnection) throws -> CompactItemPartsTable {
        Self.assembleCompactParts(
            maxLogId: maxLogId, chunks: [try fetchCompactItemPartsRangeUnlocked(minExclusive: nil, maxInclusive: nil, on: conn)]
        )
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

        try conn.forEachRow(sql, optBind(minExclusive), optBind(maxInclusive)) { r in
            let logId = r.i64(0)
            if !hasCurrentLog || logId != currentLogId {
                if hasCurrentLog { out.append((currentLogId, currentCounts)) }
                currentLogId = logId
                hasCurrentLog = true
                currentCounts = CompactPartCounts()
            }
            currentCounts.add(part: r.i(1), correct: r.i(3), total: r.i(2))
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
            if let raw = log.rawScore,
               let part = ObjectiveSetAssembler.parseTestName(log.testName, skill: skill).sectionPart,
               partRange.contains(part)
            {
                let expected = defaultSectionTotals[part] ?? 10
                correctByPart[part] += min(max(raw, 0), expected)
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

    private static let wrongOrGuessedBaseSQL = """
    SELECT log_id, is_guessed, agy_error_type, auto_error_type,
           (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)
    FROM question_items WHERE (is_correct = 0 OR is_guessed = 1)
    """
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
        var wrongOrGuessedByLog: [Int64: Int] = [:]
        var agyTypedByLog: [Int64: Int] = [:]
        var extraReviewedLogIds: Set<Int64> = []

        mutating func merge(_ other: ObjectiveErrorAccumulator) {
            listening.merge(other.listening)
            reading.merge(other.reading)
            for (k, v) in other.wrongOrGuessedByLog { wrongOrGuessedByLog[k, default: 0] += v }
            for (k, v) in other.agyTypedByLog { agyTypedByLog[k, default: 0] += v }
            extraReviewedLogIds.formUnion(other.extraReviewedLogIds)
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

        try conn.forEachRow(sql, optBind(minExclusive), optBind(maxInclusive)) { r in
            let logId = r.i64(0)
            if logId != lastLogId {
                lastLogId = logId
                lastSkillCode = logSkillTable.skillCode(forLogId: logId)
            }
            guard lastSkillCode == 1 || lastSkillCode == 2 else { return }
            acc.wrongOrGuessedByLog[logId, default: 0] += 1
            if r.bool(4) { acc.extraReviewedLogIds.insert(logId) }
            let agySlot = Self.trimmedSQLiteErrorCodeSlot(r.stmt, index: 2)
            if agySlot != nil { acc.agyTypedByLog[logId, default: 0] += 1 }
            let resolved = agySlot
                ?? Self.trimmedSQLiteErrorCodeSlot(r.stmt, index: 3)
                ?? (r.bool(1) ? 9 : 4, nil)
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

    @inline(__always)
    private static func accumulateFourCriteria(_ vals: (Double?, Double?, Double?, Double?), sums: inout [Double], counts: inout [Int]) {
        if let v = vals.0, v.isFinite { sums[0] += v; counts[0] += 1 }
        if let v = vals.1, v.isFinite { sums[1] += v; counts[1] += 1 }
        if let v = vals.2, v.isFinite { sums[2] += v; counts[2] += 1 }
        if let v = vals.3, v.isFinite { sums[3] += v; counts[3] += 1 }
    }

    private func fetchWritingDiagnosticsAndRowsUnlocked(
        includeRows: Bool, on conn: SQLiteConnection
    ) throws -> (
        criteria: WritingCriteriaAverage, tasks: [WritingTaskAverageStat],
        rows: [WritingClosedLoopRow], officialInputs: [WritingOfficialInput]
    ) {
        let sql = includeRows
            ? """
              SELECT id, practiced_date, task_type, test_name, prompt_text, status, band_overall,
                     tr_score, cc_score, lr_score, gra_score,
                     CASE WHEN TRIM(review_json) NOT IN ('', '{}') THEN 1 ELSE 0 END,
                     canonical_test_key, canonical_unit_key, source_entity_id, source_url, capture_fingerprint
              FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;
              """
            : """
              SELECT id, practiced_date, task_type, test_name, band_overall,
                     tr_score, cc_score, lr_score, gra_score,
                     canonical_test_key, canonical_unit_key, source_url, capture_fingerprint
              FROM writing_submissions WHERE attempt_status = 'active' AND status = 'graded' ORDER BY practiced_date ASC, id ASC;
              """
        var totalGraded = 0, sums = [0.0, 0.0, 0.0, 0.0], counts = [0, 0, 0, 0]
        var bandSums: [WritingTaskType: Double] = [:], bandCounts: [WritingTaskType: Int] = [:]
        var rows: [WritingClosedLoopRow] = [], officialInputs: [WritingOfficialInput] = []

        try conn.forEachRow(sql) { r in
            let id = r.i64(0)
            let practicedDate = r.str(1)
            guard let taskType = WritingTaskType(rawValue: r.str(2)) else { return }
            let testName = r.str(3)
            if includeRows {
                let status = WritingStatus(rawValue: r.str(5)) ?? .submitted
                let canonTestKey = r.str(12), canonUnitKey = r.str(13), entityId = r.str(14), url = r.str(15), fp = r.str(16)
                let isMock = canonUnitKey.hasPrefix("mock:") || CanonicalTestIdentity.isMockWriting(sourceUrl: url, captureFingerprint: fp)
                if status == .graded {
                    totalGraded += 1
                    Self.accumulateFourCriteria((r.optDbl(7), r.optDbl(8), r.optDbl(9), r.optDbl(10)), sums: &sums, counts: &counts)
                    if let band = r.optDbl(6), band.isFinite {
                        bandSums[taskType, default: 0.0] += band; bandCounts[taskType, default: 0] += 1
                        officialInputs.append(WritingOfficialInput(
                            id: id, practicedDate: practicedDate, testName: testName, taskType: taskType, bandOverall: band,
                            canonicalTestKey: canonTestKey, canonicalUnitKey: canonUnitKey, sourceUrl: url, captureFingerprint: fp
                        ))
                    }
                }
                rows.append(WritingClosedLoopRow(
                    id: id, practicedDate: practicedDate, taskType: taskType, testName: testName,
                    promptText: r.str(4), status: status, hasReviewJSON: r.bool(11), isMock: isMock,
                    canonicalTestKey: canonTestKey, sourceEntityId: entityId, sourceUrl: url, captureFingerprint: fp
                ))
            } else {
                totalGraded += 1
                Self.accumulateFourCriteria((r.optDbl(5), r.optDbl(6), r.optDbl(7), r.optDbl(8)), sums: &sums, counts: &counts)
                if let band = r.optDbl(4), band.isFinite {
                    bandSums[taskType, default: 0.0] += band; bandCounts[taskType, default: 0] += 1
                    officialInputs.append(WritingOfficialInput(
                        id: id, practicedDate: practicedDate, testName: testName, taskType: taskType, bandOverall: band,
                        canonicalTestKey: r.str(9), canonicalUnitKey: r.str(10), sourceUrl: r.str(11), captureFingerprint: r.str(12)
                    ))
                }
            }
        }
        let a = Self.averageFourCriteria(sums, counts)
        let criteria = totalGraded > 0 ? WritingCriteriaAverage(tr: a[0], cc: a[1], lr: a[2], gra: a[3], gradedCount: totalGraded) : .empty
        let tasks = [WritingTaskType.task1, .task2].map { t -> WritingTaskAverageStat in
            let c = bandCounts[t] ?? 0
            return WritingTaskAverageStat(taskType: t, averageBand: c > 0 ? (bandSums[t] ?? 0.0) / Double(c) : 0.0, count: c)
        }
        return (criteria, tasks, rows, officialInputs)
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
        return [(Skill.listening, listeningHasData), (.reading, readingHasData), (.writing, writingHasData), (.speaking, speakingHasData)]
            .first(where: \.1)?.0 ?? .listening
    }

    private struct SpeakingDiagnosticSessionRow {
        let id: Int64, practicedDate: String, bandOverall: Double, topicTitle: String
        let fc: Double?, lr: Double?, gra: Double?, p: Double?
    }

    private struct SpeakingDiagnosticPartialBucket {
        var displayTitle: String
        var p1: SpeakingDiagnosticSessionRow? = nil, p2: SpeakingDiagnosticSessionRow? = nil, p3: SpeakingDiagnosticSessionRow? = nil

        @inline(__always)
        private static func isLater(_ lhs: SpeakingDiagnosticSessionRow, than rhs: SpeakingDiagnosticSessionRow) -> Bool {
            lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate > rhs.practicedDate : lhs.id > rhs.id
        }

        mutating func update(slots: Set<Int>, with row: SpeakingDiagnosticSessionRow) {
            func put(_ slot: inout SpeakingDiagnosticSessionRow?) { if slot.map({ Self.isLater(row, than: $0) }) ?? true { slot = row } }
            if slots.contains(1) { put(&p1) }; if slots.contains(2) { put(&p2) }; if slots.contains(3) { put(&p3) }
        }

        var populatedSlots: [SpeakingDiagnosticSessionRow] { [p1, p2, p3].compactMap { $0 } }
        var latestSlot: SpeakingDiagnosticSessionRow? { populatedSlots.reduce(nil) { b, r in b.map { Self.isLater(r, than: $0) ? r : $0 } ?? r } }
        var earliestDate: String? { populatedSlots.map(\.practicedDate).min() }

        func completedPoint() -> SpeakingScorePoint? {
            guard let s1 = p1, let s2 = p2, let s3 = p3, let latest = latestSlot else { return nil }
            let band = BandCalculator.roundToHalfBand((s1.bandOverall + s2.bandOverall + s3.bandOverall) / 3.0)
            return SpeakingScorePoint(id: latest.id, practicedDate: latest.practicedDate, bandOverall: band, topicTitle: displayTitle)
        }
    }

    private func fetchSpeakingDiagnosticsAndRowsUnlocked(
        limit: Int, includeRows: Bool, on conn: SQLiteConnection
    ) throws -> (
        criteria: SpeakingCriteriaAverage, recent: [SpeakingScorePoint],
        rows: [SpeakingClosedLoopRow], officialInputs: [SpeakingOfficialInput]
    ) {
        let sql = includeRows
            ? """
              SELECT ss.id, ss.practiced_date, ss.band_overall, ss.topic_title, ss.part_scope,
                     ss.fc_score, ss.lr_score, ss.gra_score, ss.p_score,
                     ss.status, CASE WHEN TRIM(ss.review_json) NOT IN ('', '{}') THEN 1 ELSE 0 END,
                     COALESCE((SELECT MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)
                                    + MAX(CASE WHEN st.part = 2 THEN 2 ELSE 0 END)
                                    + MAX(CASE WHEN st.part = 3 THEN 4 ELSE 0 END)
                               FROM speaking_turns st WHERE st.session_id = ss.id), 0),
                     ss.canonical_test_key, ss.canonical_unit_key, ss.source_entity_id, ss.source_url, ss.capture_fingerprint
              FROM speaking_sessions ss WHERE ss.attempt_status = 'active' ORDER BY ss.practiced_date DESC, ss.id DESC;
              """
            : """
              SELECT ss.id, ss.practiced_date, ss.band_overall, ss.topic_title, ss.part_scope,
                     ss.fc_score, ss.lr_score, ss.gra_score, ss.p_score,
                     COALESCE((SELECT MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)
                                    + MAX(CASE WHEN st.part = 2 THEN 2 ELSE 0 END)
                                    + MAX(CASE WHEN st.part = 3 THEN 4 ELSE 0 END)
                               FROM speaking_turns st WHERE st.session_id = ss.id), 0),
                     ss.canonical_test_key, ss.canonical_unit_key, ss.source_url, ss.capture_fingerprint
              FROM speaking_sessions ss
              WHERE ss.attempt_status = 'active' AND ss.status = 'graded' AND ss.band_overall IS NOT NULL
              ORDER BY ss.practiced_date DESC, ss.id DESC;
              """
        let capped = max(0, limit)
        var closedLoopRows: [SpeakingClosedLoopRow] = [], officialInputs: [SpeakingOfficialInput] = []
        var directSessionsByKey: [String: SpeakingDiagnosticSessionRow] = [:]
        var unkeyedDirectSessions: [SpeakingDiagnosticSessionRow] = []
        var fullTestMaxDateByKey: [String: String] = [:], partialBuckets: [String: SpeakingDiagnosticPartialBucket] = [:]

        try conn.forEachRow(sql) { r in
            let id = r.i64(0), practicedDate = r.str(1), topicTitle = r.str(3), partScope = r.str(4)
            let status: SpeakingStatus = includeRows ? (SpeakingStatus(rawValue: r.str(9)) ?? .graded) : .graded
            let coveredParts = Set(Self.decodePartsMask(r.i(includeRows ? 11 : 9)))
            let canonTestKey = r.str(includeRows ? 12 : 10)
            let canonUnitKey = r.str(includeRows ? 13 : 11)
            let entityId = includeRows ? r.str(14) : ""
            let sourceUrl = r.str(includeRows ? 15 : 12)
            let fp = r.str(includeRows ? 16 : 13)
            let optBand = r.optDbl(2)
            if includeRows {
                closedLoopRows.append(SpeakingClosedLoopRow(
                    id: id, practicedDate: practicedDate, topicTitle: topicTitle, partScope: partScope,
                    status: status, hasReviewJSON: r.bool(10), hasBandOverall: optBand != nil,
                    canonicalTestKey: canonTestKey, sourceEntityId: entityId, sourceUrl: sourceUrl, captureFingerprint: fp
                ))
            }
            guard status == .graded, let band = optBand, band.isFinite else { return }
            officialInputs.append(SpeakingOfficialInput(
                id: id, practicedDate: practicedDate, topicTitle: topicTitle, partScope: partScope, bandOverall: band,
                coveredParts: coveredParts, canonicalTestKey: canonTestKey, canonicalUnitKey: canonUnitKey,
                sourceUrl: sourceUrl, captureFingerprint: fp
            ))
            let row = SpeakingDiagnosticSessionRow(
                id: id, practicedDate: practicedDate, bandOverall: band, topicTitle: topicTitle,
                fc: r.optDbl(5), lr: r.optDbl(6), gra: r.optDbl(7), p: r.optDbl(8)
            )
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: row.topicTitle, partScope: partScope, coveredParts: coveredParts,
                sourceEntityId: entityId, sourceUrl: sourceUrl, captureFingerprint: fp
            )
            let effectiveKey = !canonTestKey.isEmpty ? canonTestKey : resolved.canonicalTestKey
            let slots = resolved.coveredParts
            let isPartial = !slots.isEmpty && slots.count < 3
            if isPartial {
                if let canonicalTest = resolved.canonicalTestTitle, !effectiveKey.isEmpty {
                    var bucket = partialBuckets[effectiveKey] ?? SpeakingDiagnosticPartialBucket(displayTitle: canonicalTest)
                    bucket.update(slots: slots, with: row)
                    partialBuckets[effectiveKey] = bucket
                }
                return
            }
            if !effectiveKey.isEmpty {
                if let prev = directSessionsByKey[effectiveKey] {
                    if row.practicedDate > prev.practicedDate || (row.practicedDate == prev.practicedDate && row.id > prev.id) {
                        directSessionsByKey[effectiveKey] = row
                    }
                } else {
                    directSessionsByKey[effectiveKey] = row
                }
                if fullTestMaxDateByKey[effectiveKey].map({ row.practicedDate > $0 }) ?? true {
                    fullTestMaxDateByKey[effectiveKey] = row.practicedDate
                }
            } else {
                unkeyedDirectSessions.append(row)
            }
        }

        // Deduplicate canonical tests: if a complete 3-part assembled set is strictly newer across ALL slots than an older full mock,
        // the assembled set supersedes the older full mock (preventing double-counting & Frankenstein cross-date assembly).
        var supersededDirectKeys = Set<String>()
        for (key, bucket) in partialBuckets {
            guard bucket.completedPoint() != nil, let earliest = bucket.earliestDate,
                  let fullDate = fullTestMaxDateByKey[key], earliest > fullDate
            else { continue }
            supersededDirectKeys.insert(key)
        }

        let directSessions = directSessionsByKey.compactMap { key, row in
            supersededDirectKeys.contains(key) ? nil : row
        } + unkeyedDirectSessions
        var testUnitCount = 0, sums = [0.0, 0.0, 0.0, 0.0], counts = [0, 0, 0, 0]
        var completedTests: [SpeakingScorePoint] = []
        completedTests.reserveCapacity(directSessions.count + partialBuckets.count)

        for row in directSessions {
            testUnitCount += 1
            Self.accumulateFourCriteria((row.fc, row.lr, row.gra, row.p), sums: &sums, counts: &counts)
            completedTests.append(SpeakingScorePoint(id: row.id, practicedDate: row.practicedDate, bandOverall: row.bandOverall, topicTitle: row.topicTitle))
        }
        for (key, bucket) in partialBuckets {
            guard let latest = bucket.latestSlot else { continue }
            if let fullDate = fullTestMaxDateByKey[key] {
                if bucket.completedPoint() != nil {
                    guard let earliest = bucket.earliestDate, earliest > fullDate else { continue }
                } else if fullDate >= latest.practicedDate {
                    continue
                }
            }
            testUnitCount += 1
            var testSums = [0.0, 0.0, 0.0, 0.0], testCounts = [0, 0, 0, 0]
            for slot in bucket.populatedSlots {
                Self.accumulateFourCriteria((slot.fc, slot.lr, slot.gra, slot.p), sums: &testSums, counts: &testCounts)
            }
            for k in 0..<4 where testCounts[k] > 0 { sums[k] += testSums[k] / Double(testCounts[k]); counts[k] += 1 }
            if let completed = bucket.completedPoint() { completedTests.append(completed) }
        }
        completedTests.sort { lhs, rhs in
            lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate < rhs.practicedDate : lhs.id < rhs.id
        }
        let recent = capped > 0 ? Array(completedTests.suffix(capped)) : []
        let a = Self.averageFourCriteria(sums, counts)
        let criteria = testUnitCount > 0 ? SpeakingCriteriaAverage(fc: a[0], lr: a[1], gra: a[2], p: a[3], sessionCount: testUnitCount) : .empty
        return (criteria, recent, closedLoopRows, officialInputs)
    }

    public func fetchPracticeLogs(skill: Skill? = nil, includeArchived: Bool = false) throws -> [PracticeLog] {
        let cacheKey = "\(skill?.rawValue ?? "__all__"):\(includeArchived ? "all" : "active")"
        return try cachedRead(
            domains: CacheDomain.objectiveLogReadDomains,
            lookup: { $0.practiceLogs[cacheKey] },
            store: { $0.practiceLogs[cacheKey] = $1 },
            load: { conn in try fetchPracticeLogsUnlocked(skill: skill, includeArchived: includeArchived, on: conn) }
        )
    }

    private static let practiceLogsAssemblyAscSQL = """
    SELECT id, practiced_date, skill, test_name, raw_score, band_score,
           canonical_test_key, canonical_unit_key, source_entity_id
    FROM practice_logs WHERE attempt_status = 'active' ORDER BY practiced_date ASC, id ASC;
    """

    private func fetchThinPracticeLogsAscUnlocked(
        maxLogIdHint: Int64, compactParts: CompactItemPartsTable?, dashboardMode: Bool, on conn: SQLiteConnection
    ) throws -> (logs: [PracticeLog], maxLogId: Int64, skillTable: CompactLogSkillTable) {
        var logs: [PracticeLog] = []
        logs.reserveCapacity(dashboardMode ? max(64, min(Int(maxLogIdHint), 2048)) : 64)
        var skillTable = CompactLogSkillTable(maxLogId: dashboardMode ? maxLogIdHint : 0)
        var maxLogId: Int64 = 0
        var lastDate = LastUTF8StringCache()
        var testNamePool = FastSourceTestPool()

        try conn.forEachRow(Self.practiceLogsAssemblyAscSQL) { r in
            let logId = r.i64(0)
            if logId > maxLogId { maxLogId = logId }
            guard let parsedSkill = r.skill(2) else {
                Self.logWarning("Skipping practice_logs row id=\(logId) with unknown skill '\(r.str(2))'.")
                return
            }
            if dashboardMode { skillTable.set(parsedSkill, forLogId: logId) }
            let practicedDate = lastDate.columnString(r.stmt, index: 1)
            let counts = compactParts?.counts(forLogId: logId)
            let effectiveTotal = counts?.totalQuestionsSum ?? 0
            let covered = counts.map { Array($0.coveredParts).sorted() } ?? []
            let (testName, _, _) = testNamePool.intern(r.stmt, index: 3)
            logs.append(PracticeLog(
                id: logId, practicedDate: practicedDate, skill: parsedSkill,
                testName: testName, rawScore: r.optInt(4), bandScore: r.optDbl(5),
                totalQuestions: effectiveTotal, captureFingerprint: "", sourceUrl: "",
                canonicalTestKey: r.str(6), canonicalUnitKey: r.str(7), sourceEntityId: r.str(8),
                attemptStatus: .active, coveredParts: covered
            ))
        }
        return (logs, maxLogId, skillTable)
    }

    private static func backfillZeroTotalQuestions(
        _ logs: inout [PracticeLog], from compactParts: CompactItemPartsTable
    ) {
        for idx in logs.indices {
            if let counts = compactParts.counts(forLogId: logs[idx].id) {
                if logs[idx].totalQuestions == 0, counts.totalQuestionsSum > 0 {
                    logs[idx].totalQuestions = counts.totalQuestionsSum
                }
                if logs[idx].coveredParts.isEmpty, !counts.coveredParts.isEmpty {
                    logs[idx].coveredParts = counts.coveredParts.sorted()
                }
            }
        }
    }

    private static let practiceLogFullSelectSQL = """
    SELECT pl.id, pl.practiced_date, pl.skill, pl.test_name,
           pl.raw_score, pl.band_score,
           (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id) AS total_questions,
           pl.capture_fingerprint, pl.source_url,
           pl.canonical_test_key, pl.canonical_unit_key, pl.source_entity_id, pl.attempt_status,
           COALESCE((SELECT MAX(CASE WHEN qi.part = 1 THEN 1 ELSE 0 END)
                          + MAX(CASE WHEN qi.part = 2 THEN 2 ELSE 0 END)
                          + MAX(CASE WHEN qi.part = 3 THEN 4 ELSE 0 END)
                          + MAX(CASE WHEN qi.part = 4 THEN 8 ELSE 0 END)
                     FROM question_items qi WHERE qi.log_id = pl.id), 0) AS covered_parts_mask
    FROM practice_logs pl
    """

    private func readPracticeLogRow(_ r: SQLiteRow) -> PracticeLog? {
        guard let parsedSkill = r.skill(2) else {
            Self.logWarning("Skipping practice_logs row id=\(r.i64(0)) with unknown skill '\(r.str(2))'.")
            return nil
        }
        return PracticeLog(
            id: r.i64(0), practicedDate: r.str(1), skill: parsedSkill, testName: r.str(3),
            rawScore: r.optInt(4), bandScore: r.optDbl(5), totalQuestions: r.i(6),
            captureFingerprint: r.str(7), sourceUrl: r.str(8),
            canonicalTestKey: r.str(9), canonicalUnitKey: r.str(10), sourceEntityId: r.str(11),
            attemptStatus: AttemptStatus(rawValue: r.str(12)) ?? .active,
            coveredParts: Self.decodePartsMask(r.i(13))
        )
    }

    private func fetchPracticeLogsUnlocked(skill: Skill?, includeArchived: Bool = false, on conn: SQLiteConnection) throws -> [PracticeLog] {
        var clauses: [String] = []
        if !includeArchived { clauses.append("pl.attempt_status = 'active'") }
        if skill != nil { clauses.append("pl.skill = ?") }
        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = "\(Self.practiceLogFullSelectSQL) \(whereClause) ORDER BY pl.practiced_date DESC, pl.id DESC;"
        return try conn.queryRows(sql, optBind(skill?.rawValue), reserveCapacity: 64, map: readPracticeLogRow)
    }

    private static let effectiveErrorTypeExprSQL = """
    CASE WHEN TRIM(qi.agy_error_type) != '' THEN TRIM(qi.agy_error_type)
         WHEN TRIM(qi.auto_error_type) != '' THEN TRIM(qi.auto_error_type)
         WHEN qi.is_guessed = 1 THEN 'guessed_lucky' WHEN qi.is_correct = 0 THEN 'needs_review' ELSE '' END
    """

    public func fetchFirstLogIdMatching(
        skill: Skill, onlyWrong: Bool, errorCode: String?, preferredLogId: Int64? = nil
    ) throws -> Int64? {
        let code = DataDomainUtil.nonEmpty(errorCode)
        return try performRead { conn in
            var clauses: [String] = []
            if onlyWrong { clauses.append("qi.is_correct = 0") }
            if code != nil { clauses.append("\(Self.effectiveErrorTypeExprSQL) = ?") }
            let pred = clauses.isEmpty ? "1 = 1" : clauses.joined(separator: " AND ")

            if let preferredLogId {
                let checkSQL = """
                SELECT 1 FROM practice_logs pl JOIN question_items qi ON qi.log_id = pl.id
                WHERE pl.id = ? AND pl.skill = ? AND \(pred) LIMIT 1;
                """
                if try conn.queryOne(checkSQL, preferredLogId, skill.rawValue, optBind(code), map: { _ in true }) == true {
                    return preferredLogId
                }
            }

            let sql = """
            SELECT pl.id FROM practice_logs pl WHERE pl.attempt_status = 'active' AND pl.skill = ?
              AND EXISTS (SELECT 1 FROM question_items qi WHERE qi.log_id = pl.id AND \(pred))
            ORDER BY pl.practiced_date DESC, pl.id DESC LIMIT 1;
            """
            return try conn.queryOne(sql, skill.rawValue, optBind(code)) { $0.i64(0) }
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
           is_correct, is_guessed, auto_error_type, agy_error_type, agy_diagnosis,
           group_index, options_json, official_explanation, evidence_anchor_json
    FROM question_items WHERE log_id = ? ORDER BY q_num ASC, id ASC;
    """

    private func fetchQuestionItemsUnlocked(logId: Int64, on conn: SQLiteConnection) throws -> [QuestionItem] {
        try conn.queryRows(Self.questionItemsByLogSQL, logId, reserveCapacity: 40) { r in
            QuestionItem(
                id: r.i64(0), logId: r.i64(1), qNum: r.i(2), part: r.i(3),
                questionType: r.str(4), questionText: r.str(5), userAnswer: r.str(6), correctAnswer: r.str(7),
                isCorrect: r.bool(8), isGuessed: r.bool(9),
                autoErrorType: r.str(10), agyErrorType: r.str(11), agyDiagnosis: r.str(12),
                groupIndex: r.optInt(13), optionsJson: r.str(14),
                officialExplanation: r.str(15), evidenceAnchorJson: r.str(16)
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
            try conn.exec(sql, itemId)
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    public func updateQuestionErrorType(questionId: Int64, errorType: String?) throws {
        let normalized = errorType?.trimmed ?? ""
        try performConditionalWrite(invalidating: [.questionItems, .dashboard], invalidateAttachments: true) { conn in
            try conn.exec("UPDATE question_items SET agy_error_type = ?1 WHERE id = ?2 AND agy_error_type != ?1;", normalized, questionId)
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    public func fetchPracticeMaterials(logId: Int64) throws -> [PracticeMaterial] {
        try cachedRead(
            domains: .materials, lookup: { $0.practiceMaterials[logId] },
            store: { ReadCache.insertBounded($1, forKey: logId, into: &$0.practiceMaterials, limit: ReadCache.maxReviewLogEntries) },
            load: { try fetchPracticeMaterialsUnlocked(logId: logId, on: $0) }
        )
    }

    private static let practiceMaterialsByLogSQL = """
    SELECT id, log_id, part, title, content_blocks_json, question_groups_json,
           audio_url, audio_local_path
    FROM practice_materials WHERE log_id = ? ORDER BY part ASC, id ASC;
    """

    private func fetchPracticeMaterialsUnlocked(logId: Int64, on conn: SQLiteConnection) throws -> [PracticeMaterial] {
        try conn.queryRows(Self.practiceMaterialsByLogSQL, logId, reserveCapacity: 4) { r in
            PracticeMaterial(
                id: r.i64(0), logId: r.i64(1), part: r.i(2), title: r.str(3),
                contentBlocks: PracticeMaterial.decodeContentBlocks(from: r.str(4)),
                questionGroups: PracticeMaterial.decodeQuestionGroups(from: r.str(5)),
                audioUrl: r.str(6), audioLocalPath: r.str(7)
            )
        }
    }

    public func upsertPracticeMaterials(logId: Int64, materials: [PracticeMaterialDraft]) throws {
        guard !materials.isEmpty else { return }
        try performWriteTx(invalidating: .materials, invalidateAttachments: true) {
            try upsertPracticeMaterialsUnlocked(logId: logId, materials: materials, on: $0)
        }
    }

    private static func preferLocalPath(existing: String, incoming: String) -> String {
        if !incoming.isEmpty && !DataDomainUtil.isRemoteURL(incoming) { return incoming }
        return existing.isEmpty ? incoming : existing
    }

    private func upsertPracticeMaterialsUnlocked(
        logId: Int64, materials: [PracticeMaterialDraft], on conn: SQLiteConnection
    ) throws {
        let validMaterials = materials.filter { (1...4).contains($0.part) }
        guard !validMaterials.isEmpty else { return }

        // NEW-2: Freeze content_blocks_json once evidence anchors or review_drills reference this log.
        let freezeContentBlocks = ((try? conn.queryInt64(
            """
            SELECT EXISTS(
                SELECT 1 FROM question_items WHERE log_id = ? AND TRIM(evidence_anchor_json) NOT IN ('', '{}')
                UNION ALL
                SELECT 1 FROM review_drills WHERE log_id = ?
            );
            """, logId, logId
        )) ?? 0) != 0

        var existingByPart: [Int: (String, String, String, String, String)] = [:]
        let exSQL = """
        SELECT part, title, content_blocks_json, question_groups_json,
               audio_url, audio_local_path FROM practice_materials WHERE log_id = ?;
        """
        try conn.forEachRow(exSQL, logId) { r in
            existingByPart[r.i(0)] = (
                r.str(1).trimmed, r.str(2), r.str(3), r.str(4).trimmed, r.str(5).trimmed
            )
        }

        let sql = """
        INSERT INTO practice_materials (
            log_id, part, title, content_blocks_json, question_groups_json,
            audio_url, audio_local_path
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(log_id, part) DO UPDATE SET
            title = excluded.title,
            content_blocks_json = excluded.content_blocks_json, question_groups_json = excluded.question_groups_json,
            audio_url = excluded.audio_url, audio_local_path = excluded.audio_local_path;
        """
        try conn.execBatch(sql, items: validMaterials) { stmt, m in
            var title = m.title.trimmed
            var blocksJSON = m.contentBlocksJSON
            var groupsJSON = m.questionGroupsJSON
            var audioUrl = m.audioUrl.trimmed
            var audioLocal = m.audioLocalPath.trimmed
            if let ex = existingByPart[m.part] {
                title = Self.pickRicherTitle(existing: ex.0, incoming: title)
                let exBlocks = PracticeMaterial.decodeContentBlocks(from: ex.1)
                if !exBlocks.isEmpty && (freezeContentBlocks || m.contentBlocks.isEmpty
                    || Self.contentBlocksRichness(m.contentBlocks) < Self.contentBlocksRichness(exBlocks)) { blocksJSON = ex.1 }
                let exGroups = PracticeMaterial.decodeQuestionGroups(from: ex.2)
                let merged = Self.mergeQuestionGroupsPreservingRichness(existing: exGroups, incoming: m.questionGroups)
                groupsJSON = merged.isEmpty ? (exGroups.isEmpty ? groupsJSON : ex.2) : LenientJSON.encodeArray(merged)
                if audioUrl.isEmpty { audioUrl = ex.3 }
                audioLocal = Self.preferLocalPath(existing: ex.4, incoming: audioLocal)
            }
            bindParams(stmt, logId, m.part, title, blocksJSON, groupsJSON, audioUrl, audioLocal)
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

    private static let genericTestNames: Set<String> = [
        "ielts reading practice", "ielts listening practice", "ielts writing practice",
        "ielts reading", "ielts listening", "ielts writing", "阅读套题", "听力套题", "写作练习",
    ]

    private static func isGenericTestName(_ name: String) -> Bool {
        let lower = name.trimmed.lowercased()
        return lower.isEmpty || genericTestNames.contains(lower)
            || (lower.count <= 4 && (lower.hasPrefix("剑") || lower.hasPrefix("c")))
    }

    private static let koolearnWriteHtmlIdRegex = DataDomainUtil.rx(
        #"/ielts/write/([^/?#]+?)(?:\.(?:html\.json|html|json))$"#, [.caseInsensitive]
    )
    private static let speakingRecordFilenameRegex = DataDomainUtil.rx(
        #"ieltsrecord_\d{10,}"#, [.caseInsensitive]
    )
    private static let speakingMultiSlashRegex = DataDomainUtil.rx(#"/{2,}"#)
    private static let speakingHtmlIdRegex = DataDomainUtil.rx(
        #"/ielts/speak/([^/?#]+?)(?:\.(?:html\.json|html|json))$"#, [.caseInsensitive]
    )
    private static let speakingFingerprintEntityRegex = DataDomainUtil.rx(
        #"^[^:]+:speaking:(?:q|part23):([^:]+)(?::\d{4}-\d{2}-\d{2})?$"#, [.caseInsensitive]
    )

    internal static func canonicalSpeakingAudioMatchKey(_ raw: String) -> String {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return "" }
        if let m = DataDomainUtil.firstMatch(speakingRecordFilenameRegex, in: trimmed),
           let r = Range(m.range(at: 0), in: trimmed)
        {
            // Millisecond recording filename token is globally unique across CDN hosts and re-signs
            return "ieltsrecord:\(trimmed[r].lowercased())"
        }
        return AttachmentStore.canonicalRemoteURLKey(trimmed) ?? trimmed
    }

    internal static func isSameSpeakingUserAudio(
        existingUrl: String, existingLocal: String, incomingUrl: String, incomingLocal: String,
        attachmentStore: AttachmentStore? = nil
    ) -> Bool {
        let exLocal = existingLocal.trimmed
        let inLocalRaw = incomingLocal.trimmed
        if !exLocal.isEmpty && !inLocalRaw.isEmpty { return exLocal == inLocalRaw }
        let inResolvedLocal = !inLocalRaw.isEmpty
            ? inLocalRaw
            : (incomingUrl.trimmed.isEmpty ? "" : (attachmentStore?.cachedRelativePath(forRemoteURL: incomingUrl.trimmed) ?? ""))
        if !exLocal.isEmpty && !inResolvedLocal.isEmpty && exLocal == inResolvedLocal { return true }
        let exUrlKey = canonicalSpeakingAudioMatchKey(existingUrl)
        let inUrlKey = canonicalSpeakingAudioMatchKey(incomingUrl)
        return !exUrlKey.isEmpty && !inUrlKey.isEmpty && exUrlKey == inUrlKey
    }

    private static func extractURLEntityId(
        from sourceUrl: String, pathTokens: [String], queryKeys: [String], nonEntity: Set<String>, htmlRegex: NSRegularExpression?
    ) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(sourceUrl), let comps = URLComponents(string: trimmed) else { return nil }
        let lowerPath = comps.path.lowercased()
        guard pathTokens.contains(where: lowerPath.contains) else { return nil }
        func validId(_ raw: String?) -> String? {
            let norm = (raw ?? "").trimmed.lowercased()
            return (!norm.isEmpty && !nonEntity.contains(norm)) ? norm : nil
        }
        if let items = comps.queryItems {
            for key in queryKeys {
                if let hit = validId(items.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value) { return hit }
            }
        }
        return validId(DataDomainUtil.firstCapture(htmlRegex, in: lowerPath))
    }

    private static func extractSpeakingEntityId(fingerprint: String, sourceUrl: String) -> String? {
        if let hit = DataDomainUtil.nonEmpty(DataDomainUtil.firstCapture(speakingFingerprintEntityRegex, in: fingerprint.trimmed)) {
            return hit.lowercased()
        }
        return extractURLEntityId(
            from: sourceUrl, pathTokens: ["/speak"], queryKeys: ["id", "questionId", "question_id", "parentLabelId"],
            nonEntity: ["answer", "result", "list", "index", "practice", "part2", "part3", "part23"], htmlRegex: speakingHtmlIdRegex
        )
    }

    public static func canonicalWritingComparisonText(_ raw: String) -> String {
        let normalizedQuotes = DataDomainUtil.normalizeSmartQuotes(raw, includeDouble: true, includeDashes: true)
        return DataDomainUtil.collapseWhitespace(normalizedQuotes).lowercased()
    }

    private static func canonicalWritingPromptKey(_ raw: String) -> String {
        CaptureCanonicalIdentity.stripTimingPrefix(raw).lowercased()
    }

    private static func writingParagraphCount(_ raw: String) -> Int {
        raw.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.count
    }

    private static func extractKoolearnWritingQuestionId(from sourceUrl: String) -> String? {
        extractURLEntityId(
            from: sourceUrl, pathTokens: ["/write", "/writing"], queryKeys: ["id", "questionId", "question_id"],
            nonEntity: [
                "answer", "result", "end", "lyric", "index", "list", "practice",
                "report", "analysis", "test", "mock", "newmock", "paper", "practical",
            ],
            htmlRegex: koolearnWriteHtmlIdRegex
        )
    }

    private static func pickRicherTitle(
        existing: String, incoming: String, mergedTotalQuestions: Int = 0, skill: Skill? = nil
    ) -> String {
        let ex = existing.trimmed
        let inc = incoming.trimmed
        guard !inc.isEmpty else { return ex }
        guard !ex.isEmpty else { return inc }
        if isGenericTestName(ex) != isGenericTestName(inc) { return isGenericTestName(ex) ? inc : ex }
        let exId = CanonicalTestIdentity.parseTestHeader(from: ex, skill: skill, allowWritingTaskStrip: true)
        let incId = CanonicalTestIdentity.parseTestHeader(from: inc, skill: skill, allowWritingTaskStrip: true)
        // D7: Never downgrade a full 40q mock title ("剑16 Test 2") to a single-part title ("剑16 Test 2 Passage 1")
        if mergedTotalQuestions >= BandCalculator.fullTestMinimumQuestions {
            if exId.hasTestLevel && exId.sectionPart == nil && incId.sectionPart != nil { return ex }
            if exId.hasTestLevel && exId.sectionPart != nil && incId.hasTestLevel && incId.sectionPart == nil {
                if exId.canonicalTestKey.isEmpty || incId.canonicalTestKey.isEmpty || exId.canonicalTestKey == incId.canonicalTestKey {
                    return inc
                }
            }
            if exId.hasTestLevel && exId.sectionPart != nil && incId.sectionPart != nil,
               let fullTitle = exId.canonicalTestTitle
            { return fullTitle }
        }
        if !exId.hasTestLevel && incId.hasTestLevel {
            if exId.bookNumber == nil || incId.bookNumber == nil || exId.bookNumber == incId.bookNumber { return inc }
        }
        if exId.hasTestLevel && (!incId.hasTestLevel || exId.inlineTaskType != nil) { return ex }
        if inc.count > ex.count && inc.lowercased().contains(ex.lowercased()) {
            if mergedTotalQuestions >= BandCalculator.fullTestMinimumQuestions && incId.sectionPart != nil { return ex }
            return inc
        }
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
            try conn.queryRows(sql, cleanSkill) { r in
                let test = r.str(0).trimmed
                let url = r.str(1).trimmed
                return (!test.isEmpty && !url.isEmpty) ? (sourceTest: test, sourceUrl: url) : nil
            }
        }
    }

    private func loadBackfillCandidatesAndSummary<T>(
        skill: Skill?, fetchCandidates: (SQLiteConnection) throws -> [T]
    ) throws -> (candidates: [T], summary: [Int64: LogMaterialBackfillSummary]) {
        if let skill, skill != .reading && skill != .listening { return ([], [:]) }
        let check = checkCache(domains: .materialBackfillReadDomains) { $0.materialBackfillSummary }
        let cached: [Int64: LogMaterialBackfillSummary]? = if case .hit(let v) = check { v } else { nil }
        let result = try performReadTx { conn -> ([T], [Int64: LogMaterialBackfillSummary]) in
            let rows = try fetchCandidates(conn)
            guard !rows.isEmpty else { return ([], [:]) }
            return (rows, try cached ?? fetchMaterialBackfillSummaryUnlocked(on: conn))
        }
        if case .miss(let epochs, true) = check, !result.0.isEmpty {
            commitCache(domains: .materialBackfillReadDomains, readEpochs: epochs) { $0.materialBackfillSummary = result.1 }
        }
        return result
    }

    public func countLogsNeedingMaterialBackfill(skill: Skill? = nil) throws -> Int {
        let (candidates, byLogId) = try loadBackfillCandidatesAndSummary(skill: skill) { conn in
            let sql = skill != nil
                ? "SELECT id, skill FROM practice_logs WHERE attempt_status = 'active' AND skill = ?;"
                : "SELECT id, skill FROM practice_logs WHERE attempt_status = 'active' AND skill IN ('reading', 'listening');"
            return try conn.queryRows(sql, optBind(skill?.rawValue)) { r in
                r.skill(1).map { (id: r.i64(0), skill: $0) }
            }
        }
        let store = attachmentStore
        return candidates.reduce(0) {
            $0 + (Self.needsMaterialBackfill(skill: $1.skill, summary: byLogId[$1.id], attachmentStore: store) ? 1 : 0)
        }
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
        try conn.forEachRow(matSQL) { r in
            let mediaJSON = r.str(4).trimmed
            let groupImages: [QuestionGroupImageBackfillState] = mediaJSON.isEmpty ? []
                : LenientJSON.decodeLossyArray(RichnessGroupMediaLite.self, from: mediaJSON).compactMap { g in
                    let remoteCount = g.imageUrls.filter { !$0.trimmed.isEmpty }.count
                    let reqDiagram = DataDomainUtil.isVisualDiagramType(g.questionType)
                    guard remoteCount > 0 || reqDiagram else { return nil }
                    return (remoteCount, g.imageLocalPaths.map(\.trimmed).filter { !$0.isEmpty }, reqDiagram)
                }
            summaryByLogId[r.i64(0), default: ([], [:])].partsByNumber[r.i(1)] = (r.bool(2), r.str(3).trimmed, groupImages)
        }
        try conn.forEachRow("SELECT DISTINCT log_id, part FROM question_items WHERE part BETWEEN 1 AND 4;") { r in
            summaryByLogId[r.i64(0), default: ([], [:])].expectedParts.insert(r.i(1))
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
            if skill == .listening, !DataDomainUtil.isLocalCachedPath(state.audioLocalPath, in: store) { return true }
            for gi in state.groupImages {
                let cached = gi.localImagePaths.filter { DataDomainUtil.isLocalCachedPath($0, in: store) }.count
                if (gi.remoteImageCount > 0 && gi.remoteImageCount > cached) || (gi.requiresVisualDiagram && cached == 0) { return true }
            }
        }
        return false
    }

    public func fetchLogsNeedingMaterialBackfill(skill: Skill? = nil) throws -> [PracticeLog] {
        let (candidateLogs, summaryByLogId) = try loadBackfillCandidatesAndSummary(skill: skill) { conn in
            let suffix = skill != nil
                ? "WHERE pl.attempt_status = 'active' AND pl.skill = ? ORDER BY pl.id ASC;"
                : """
                WHERE pl.attempt_status = 'active' AND pl.skill IN ('reading', 'listening')
                ORDER BY CASE pl.skill WHEN 'reading' THEN 0 WHEN 'listening' THEN 1 ELSE 2 END ASC, pl.id ASC;
                """
            return try conn.queryRows("\(Self.practiceLogFullSelectSQL) \(suffix)", optBind(skill?.rawValue), map: readPracticeLogRow)
        }
        let store = attachmentStore
        return candidateLogs.filter { Self.needsMaterialBackfill(skill: $0.skill, summary: summaryByLogId[$0.id], attachmentStore: store) }
    }

    @discardableResult
    public func pruneOrphanAttachments(minimumAgeSeconds: TimeInterval = 60) throws -> Int {
        if isReadOnly { throw DatabaseError.readOnlyDatabase }
        var totalDeleted = 0
        for attempt in 0..<2 {
            let (epochBefore, dvBefore) = cacheLock.withLock {
                (attachmentWriteEpoch, ensureVersionProbeLocked().flatMap { try? $0.queryDataVersion() })
            }
            let referenced = try performReadTx { try collectReferencedAttachmentPathsUnlocked(on: $0) }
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
        UNION SELECT DISTINCT question_audio_local_path FROM speaking_turns WHERE TRIM(question_audio_local_path) != ''
        UNION SELECT DISTINCT user_audio_local_path FROM speaking_turns WHERE TRIM(user_audio_local_path) != ''
        UNION SELECT DISTINCT model_answer_audio_local_path FROM speaking_turns WHERE TRIM(model_answer_audio_local_path) != ''
        UNION SELECT DISTINCT user_audio_local_path FROM review_drills WHERE TRIM(user_audio_local_path) != '';
        """
        try conn.forEachRow(directSQL) {
            if let p = DataDomainUtil.nonEmpty($0.str(0)) { referenced.insert(p) }
        }
        let writingImgSQL = "SELECT image_paths_json FROM writing_submissions WHERE TRIM(image_paths_json) NOT IN ('', '[]');"
        try conn.forEachRow(writingImgSQL) { referenced.formUnion(WritingSubmission.decodeImagePaths(from: $0.str(0))) }
        let groupImgSQL = "SELECT question_groups_json FROM practice_materials WHERE INSTR(question_groups_json, 'image_local_paths') > 0;"
        try conn.forEachRow(groupImgSQL) { r in
            for g in LenientJSON.decodeLossyArray(RichnessGroupMediaLite.self, from: r.str(0)) {
                for p in g.imageLocalPaths { if let t = DataDomainUtil.nonEmpty(p) { referenced.insert(t) } }
            }
        }
        return referenced
    }

    private static let writingSubmissionSelectColumnsSQL = """
    id, practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text, word_count, duration_sec, status,
    band_overall, tr_score, cc_score, lr_score, gra_score, review_json, capture_fingerprint, source_url,
    canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
    """

    public func fetchWritingSubmissions(includeArchived: Bool = false) throws -> [WritingSubmission] {
        try cachedRead(
            domains: CacheDomain.writingReadDomains,
            lookup: { includeArchived ? $0.writingSubmissionsAll : $0.writingSubmissions },
            store: { if includeArchived { $0.writingSubmissionsAll = $1 } else { $0.writingSubmissions = $1 } },
            load: { conn in
                let whereClause = includeArchived ? "" : "WHERE attempt_status = 'active' "
                let sql = "SELECT \(Self.writingSubmissionSelectColumnsSQL) FROM writing_submissions \(whereClause)ORDER BY practiced_date DESC, id DESC;"
                return try conn.queryRows(sql, map: readWritingSubmissionRow)
            }
        )
    }

    public func fetchWritingSubmission(id: Int64) throws -> WritingSubmission? {
        try cachedOptionalRead(
            domains: CacheDomain.writingReadDomains,
            lookup: { $0.writingSubmissionById[id] },
            store: { ReadCache.insertBounded($1, forKey: id, into: &$0.writingSubmissionById) },
            load: { conn in
                let sql = "SELECT \(Self.writingSubmissionSelectColumnsSQL) FROM writing_submissions WHERE id = ? LIMIT 1;"
                return try conn.queryOne(sql, id, map: readWritingSubmissionRow)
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

        try conn.forEachRow(Self.writingClipsBySourceSQL) { r in
            let (rawSource, sourceId, isNew) = sourcePool.intern(r.stmt, index: 0)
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
            buckets[idx].entries.append((r.str(1), lastCreated.columnString(r.stmt, index: 2), r.i64(3)))
        }
        return buckets
    }

    public func fetchWritingClippedTexts(for submission: WritingSubmission) throws -> [String] {
        let key = WritingClipMatchCacheKey(
            taskType: submission.taskType, testName: submission.testName, promptText: submission.promptText
        )
        let state = inspectCache(domains: .studyClips) { cache, _ in
            (cache.writingClippedTexts[key], cache.writingClipsBySource)
        }
        if let hit = state.value?.0 {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return hit
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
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

    private static func canonicalizeWritingReviewJSON(_ reviewJSON: String) throws -> String {
        let normalized = DataDomainUtil.nonEmpty(reviewJSON) ?? "{}"
        guard let data = normalized.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else {
            throw DatabaseError.invalidData("review_json must be a valid JSON object.")
        }
        if parsed.isEmpty { return "{}" }
        let compactRaw: String = (try? JSONSerialization.data(
            withJSONObject: parsed, options: [.sortedKeys, .withoutEscapingSlashes]
        )).flatMap { String(data: $0, encoding: .utf8) } ?? normalized
        if let decoded = WritingReviewPayload.decode(from: normalized) {
            return LenientJSON.encodeJSON(decoded, fallback: compactRaw)
        }
        return compactRaw
    }

    public func updateWritingReviewJSON(id: Int64, reviewJSON: String) throws {
        let normalized = try Self.canonicalizeWritingReviewJSON(reviewJSON)
        try performConditionalWrite(invalidating: .writing) { conn in
            let didUpdate = try inTransaction(on: conn) { () -> Bool in
                guard let existing = try conn.queryOne(
                    "SELECT review_json FROM writing_submissions WHERE id = ? LIMIT 1;", id, map: { $0.str(0) }
                ) else { throw DatabaseError.invalidData("Writing submission \(id) not found.") }
                guard existing != normalized else { return false }
                try conn.exec("UPDATE writing_submissions SET review_json = ? WHERE id = ?;", normalized, id)
                return true
            }
            return ((), didUpdate)
        }
    }

    @discardableResult
    public func updateWritingReviewWithDrills(
        id: Int64,
        reviewJSON: String,
        drills: [ReviewDrillDraft]?,
        strictDrills: Bool = true,
        resetDrillProgress: Bool = false
    ) throws -> ReviewDrillSyncResult? {
        let normalized = try Self.canonicalizeWritingReviewJSON(reviewJSON)
        let domains: CacheDomain = drills != nil ? [.writing, .reviewDrills] : .writing
        return try performWriteTx(invalidating: domains) { conn in
            guard let existing = try conn.queryOne(
                "SELECT review_json FROM writing_submissions WHERE id = ? LIMIT 1;", id, map: { $0.str(0) }
            ) else {
                throw DatabaseError.invalidData("Writing submission \(id) not found.")
            }
            if existing != normalized {
                try conn.exec("UPDATE writing_submissions SET review_json = ? WHERE id = ?;", normalized, id)
            }
            guard let drills else { return nil }
            return try syncReviewDrillsUnlocked(
                target: .writingSubmission(id), drills: drills, strict: strictDrills,
                resetProgress: resetDrillProgress, on: conn
            )
        }
    }

    private func readWritingSubmissionRow(_ r: SQLiteRow) -> WritingSubmission {
        let taskType = WritingTaskType(rawValue: r.str(2)) ?? .task2
        let reviewJSON = r.str(15)
        return WritingSubmission(
            id: r.i64(0), practicedDate: r.str(1), taskType: taskType, testName: r.str(3),
            promptText: r.str(4), imagePaths: WritingSubmission.decodeImagePaths(from: r.str(5)),
            essayText: r.str(6), wordCount: r.i(7), durationSec: r.i(8),
            status: WritingStatus(rawValue: r.str(9)) ?? .submitted,
            bandOverall: r.optDbl(10), trScore: r.optDbl(11), ccScore: r.optDbl(12), lrScore: r.optDbl(13), graScore: r.optDbl(14),
            captureFingerprint: r.str(16), sourceUrl: r.str(17),
            reviewJSON: (reviewJSON == "{}" || reviewJSON.trimmed.isEmpty) ? "{}" : reviewJSON,
            canonicalTestKey: r.str(18), canonicalUnitKey: r.str(19), sourceEntityId: r.str(20),
            attemptStatus: AttemptStatus(rawValue: r.str(21)) ?? .active
        )
    }

    private static let speakingSessionSelectColumnsSQL = """
    id, practiced_date, topic_title, part_scope, status,
    band_overall, fc_score, lr_score, gra_score, p_score, review_json,
    capture_fingerprint, source_url,
    canonical_test_key, canonical_unit_key, source_entity_id, attempt_status,
    COALESCE((SELECT MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)
                   + MAX(CASE WHEN st.part = 2 THEN 2 ELSE 0 END)
                   + MAX(CASE WHEN st.part = 3 THEN 4 ELSE 0 END)
              FROM speaking_turns st WHERE st.session_id = speaking_sessions.id), 0) AS covered_parts_mask
    """

    private static let speakingTurnSelectColumnsSQL = """
    id, session_id, part, turn_order, source_question_key, examiner_question,
    question_audio_url, question_audio_local_path, question_audio_duration_sec,
    user_audio_url, user_audio_local_path, user_audio_duration_sec, user_transcript,
    analysis_json, model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec
    """

    public func fetchSpeakingSessions(includeArchived: Bool = false) throws -> [SpeakingSession] {
        try cachedRead(
            domains: .speaking,
            lookup: { includeArchived ? $0.speakingSessionsAll : $0.speakingSessions },
            store: { if includeArchived { $0.speakingSessionsAll = $1 } else { $0.speakingSessions = $1 } },
            load: {
                let whereClause = includeArchived ? "" : "WHERE attempt_status = 'active' "
                return try $0.queryRows(
                    "SELECT \(Self.speakingSessionSelectColumnsSQL) FROM speaking_sessions \(whereClause)ORDER BY practiced_date DESC, id DESC;",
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
            "SELECT \(Self.speakingSessionSelectColumnsSQL) FROM speaking_sessions WHERE id = ? LIMIT 1;", id, map: readSpeakingSessionRow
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
        return try conn.queryRows(sql, sessionId, map: readSpeakingTurnRow)
    }

    public func fetchSpeakingSessionBundle(id: Int64) throws -> (session: SpeakingSession, turns: [SpeakingTurn])? {
        let state = inspectCache(domains: .speaking) { cache, _ in
            (cache.speakingSessionById[id], cache.speakingTurns[id])
        }
        if let s = state.value?.0, let t = state.value?.1 {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return (s, t)
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
        let loaded: (SpeakingSession, [SpeakingTurn])? = try performReadTx { conn in
            let session = try state.value?.0 ?? fetchSpeakingSessionUnlocked(id: id, on: conn)
            guard let session else { return nil }
            let turns = try state.value?.1 ?? fetchSpeakingTurnsUnlocked(sessionId: id, on: conn)
            return (session, turns)
        }
        if state.canCache, let loaded {
            commitCache(domains: .speaking, readEpochs: state.epochs) { cache in
                ReadCache.insertBounded(loaded.0, forKey: id, into: &cache.speakingSessionById)
                ReadCache.insertBounded(loaded.1, forKey: id, into: &cache.speakingTurns)
            }
        }
        return loaded
    }

    private static func preferNonEmpty(_ incoming: String?, fallback: String) -> String {
        DataDomainUtil.nonEmpty(incoming) ?? fallback
    }

    private static func matchExistingSpeakingTurn(
        in turns: [SpeakingTurn], byKey: [String: SpeakingTurn], key: String, part: Int?, order: Int?, question: String? = nil
    ) -> SpeakingTurn? {
        let normKey = key.trimmed.lowercased()
        func canFallback(_ c: SpeakingTurn) -> Bool {
            let ck = c.sourceQuestionKey.trimmed.lowercased()
            return normKey.isEmpty || ck.isEmpty || ck == normKey
        }
        if !normKey.isEmpty, let hit = byKey[normKey] { return hit }
        if let part, let order, let hit = turns.first(where: { $0.part == part && $0.turnOrder == order && canFallback($0) }) { return hit }
        if let part, let question, !question.isEmpty {
            let normQ = DataDomainUtil.collapseWhitespace(question).lowercased()
            return turns.first {
                $0.part == part && DataDomainUtil.collapseWhitespace($0.examinerQuestion).lowercased() == normQ && canFallback($0)
            }
        }
        return nil
    }

    private static func indexSpeakingTurnsByKey(_ turns: [SpeakingTurn]) -> [String: SpeakingTurn] {
        var map: [String: SpeakingTurn] = [:]
        for turn in turns {
            if let key = DataDomainUtil.nonEmpty(turn.sourceQuestionKey)?.lowercased(), map[key] == nil {
                map[key] = turn
            }
        }
        return map
    }

    private static let upsertSpeakingTurnSQL = """
    INSERT INTO speaking_turns (
        id, session_id, part, turn_order, source_question_key, examiner_question,
        question_audio_url, question_audio_local_path, question_audio_duration_sec,
        user_audio_url, user_audio_local_path, user_audio_duration_sec,
        user_transcript, analysis_json,
        model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
        source_question_key = excluded.source_question_key, examiner_question = excluded.examiner_question,
        question_audio_url = excluded.question_audio_url,
        question_audio_local_path = excluded.question_audio_local_path,
        question_audio_duration_sec = excluded.question_audio_duration_sec,
        user_audio_url = excluded.user_audio_url, user_audio_local_path = excluded.user_audio_local_path,
        user_audio_duration_sec = excluded.user_audio_duration_sec,
        user_transcript = excluded.user_transcript,
        analysis_json = excluded.analysis_json, model_answer_text = excluded.model_answer_text,
        model_answer_audio_local_path = excluded.model_answer_audio_local_path,
        model_answer_audio_duration_sec = excluded.model_answer_audio_duration_sec;
    """

    private static func bindSpeakingTurnUpsert(
        _ stmt: OpaquePointer, id: Int64?, sessionId: Int64, part: Int, turnOrder: Int, sourceKey: String, question: String,
        qUrl: String, qLocal: String, qDur: Double?, uUrl: String, uLocal: String, uDur: Double?,
        transcript: String, analysisJSON: String,
        modelText: String, modelAudioLocal: String, modelAudioDur: Double?
    ) {
        bindParams(
            stmt, id, sessionId, part, turnOrder, sourceKey, question, qUrl, qLocal, qDur,
            uUrl, uLocal, uDur, transcript, analysisJSON, modelText, modelAudioLocal, modelAudioDur
        )
    }

    private static func validateSpeakingBandScores(_ update: SpeakingSessionReviewUpdate) throws -> [Double?] {
        try [update.bandOverall, update.fcScore, update.lrScore, update.graScore, update.pScore].map { v -> Double? in
            guard let v else { return nil }
            guard v.isFinite, (0.0...9.0).contains(v) else {
                throw DatabaseError.invalidData("Speaking band score \(v) is out of range 0.0...9.0.")
            }
            return v
        }
    }

    private static func resolveSpeakingTurnMatch(
        _ tu: SpeakingTurnReviewUpdate, idx: Int, sessionId: Int64,
        existingTurns: [SpeakingTurn], byId: [Int64: SpeakingTurn], byKey: [String: SpeakingTurn]
    ) throws -> (matched: SpeakingTurn?, question: String) {
        let keyTrim = (tu.sourceQuestionKey ?? "").trimmed
        let ex: SpeakingTurn?
        if let tid = tu.turnId {
            guard let found = byId[tid] else {
                throw DatabaseError.invalidData("Speaking turn_id \(tid) does not exist in session \(sessionId).")
            }
            ex = found
        } else {
            ex = matchExistingSpeakingTurn(in: existingTurns, byKey: byKey, key: keyTrim, part: tu.part, order: tu.turnOrder)
        }
        guard let question = ex.map({ preferNonEmpty(tu.examinerQuestion, fallback: $0.examinerQuestion) })
            ?? DataDomainUtil.nonEmpty(tu.examinerQuestion)
        else {
            throw DatabaseError.invalidData("Speaking turn update #\(idx) did not match an existing turn and lacks examiner_question.")
        }
        return (ex, question)
    }

    private static func isClearedJSONObject(_ raw: String) -> Bool {
        let t = raw.trimmed
        if t.isEmpty || t == "{}" { return true }
        return (t.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?.isEmpty ?? false
    }

    public func preflightSpeakingReviewUpdate(sessionId: Int64, update: SpeakingSessionReviewUpdate) throws -> [String] {
        guard let bundle = try fetchSpeakingSessionBundle(id: sessionId) else {
            throw DatabaseError.invalidData("Speaking session \(sessionId) not found.")
        }
        _ = try Self.validateSpeakingBandScores(update)
        let exTurns = bundle.turns
        let turnsById = Dictionary(uniqueKeysWithValues: exTurns.map { ($0.id, $0) })
        let turnsByKey = Self.indexSpeakingTurnsByKey(exTurns)

        var warnings: [String] = []
        if let revStr = try update.resolvedReviewJSON(), !Self.isClearedJSONObject(revStr),
           SpeakingSessionReviewPayload.decode(from: revStr) == nil
        {
            warnings.append("Session review_json is not valid SpeakingSessionReviewPayload JSON")
        }
        for (idx, u) in update.turns.enumerated() {
            let matched = try Self.resolveSpeakingTurnMatch(
                u, idx: idx, sessionId: sessionId, existingTurns: exTurns, byId: turnsById, byKey: turnsByKey
            ).matched
            let label = matched.map { "Turn #\($0.id) (P\($0.part) Q\($0.turnOrder))" } ?? "Turn update[\(idx)]"
            let payload: SpeakingTurnAnalysisPayload?
            if let explicit = u.analysisPayload {
                payload = explicit.isEmpty ? nil : explicit
            } else if let jsonStr = try u.resolvedAnalysisJSON() {
                payload = Self.isClearedJSONObject(jsonStr) ? nil : SpeakingTurnAnalysisPayload.decode(from: jsonStr)
                if !Self.isClearedJSONObject(jsonStr) && payload == nil {
                    warnings.append("\(label): analysis_json is not valid SpeakingTurnAnalysisPayload JSON")
                }
            } else if (u.userTranscript != nil || u.modelAnswerText != nil), let old = matched?.analysisJSON,
                      !Self.isClearedJSONObject(old)
            {
                payload = SpeakingTurnAnalysisPayload.decode(from: old)
            } else {
                payload = nil
            }
            if let payload {
                warnings.append(contentsOf: payload.validateAlignment(
                    against: u.userTranscript ?? matched?.userTranscript ?? "",
                    modelAnswerText: u.modelAnswerText ?? matched?.modelAnswerText ?? ""
                ).map { "\(label): \($0)" })
            }
        }
        return warnings
    }

    @discardableResult
    public func updateSpeakingReview(sessionId: Int64, update: SpeakingSessionReviewUpdate) throws -> SpeakingReviewUpdateResult {
        try updateSpeakingReviewWithDrills(sessionId: sessionId, update: update, drills: nil).review
    }

    @discardableResult
    public func updateSpeakingReviewWithDrills(
        sessionId: Int64, update: SpeakingSessionReviewUpdate, drills: [ReviewDrillDraft]?,
        strictDrills: Bool = true, resetDrillProgress: Bool = false
    ) throws -> (review: SpeakingReviewUpdateResult, drillSync: ReviewDrillSyncResult?) {
        let resolvedReviewJSON = try update.resolvedReviewJSON()
        let resolvedTurnAnalyses = try update.turns.map { try $0.resolvedAnalysisJSON() }
        let bands = try Self.validateSpeakingBandScores(update)
        let domains: CacheDomain = drills != nil
            ? [.speaking, .objectiveLogs, .dashboard, .reviewDrills] : [.speaking, .objectiveLogs, .dashboard]
        return try performWriteTx(invalidating: domains, invalidateAttachments: true) { conn in
            let review = try updateSpeakingReviewUnlocked(
                sessionId: sessionId, update: update, resolvedReviewJSON: resolvedReviewJSON,
                resolvedTurnAnalyses: resolvedTurnAnalyses, bands: bands, on: conn
            )
            let drillSync = try drills.map {
                try syncReviewDrillsUnlocked(
                    target: .speakingSession(sessionId), drills: $0, strict: strictDrills,
                    resetProgress: resetDrillProgress, on: conn
                )
            }
            return (review, drillSync)
        }
    }

    private func updateSpeakingReviewUnlocked(
        sessionId: Int64,
        update: SpeakingSessionReviewUpdate,
        resolvedReviewJSON: String?,
        resolvedTurnAnalyses: [String?],
        bands: [Double?],
        on conn: SQLiteConnection
    ) throws -> SpeakingReviewUpdateResult {
        guard let exSess = try fetchSpeakingSessionUnlocked(id: sessionId, on: conn) else {
            throw DatabaseError.invalidData("Speaking session \(sessionId) not found.")
        }
        let exTurns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        let finalTopic = Self.preferNonEmpty(update.topicTitle, fallback: exSess.topicTitle)
        let finalScope = Self.preferNonEmpty(update.partScope, fallback: exSess.partScope)
        let finalDate = Self.preferNonEmpty(update.practicedDate, fallback: exSess.practicedDate)
        let exBands = [exSess.bandOverall, exSess.fcScore, exSess.lrScore, exSess.graScore, exSess.pScore]
        let fb = zip(bands, exBands).map { $0 ?? $1 }
        let finalStatus = update.status ?? ((bands[0] != nil && bands[1...4].contains { $0 != nil }) ? .graded : exSess.status)
        let finalReviewJSON = resolvedReviewJSON ?? exSess.reviewJSON

        let updateSessSQL = """
        UPDATE speaking_sessions SET practiced_date = ?, topic_title = ?, part_scope = ?, status = ?,
            band_overall = ?, fc_score = ?, lr_score = ?, gra_score = ?, p_score = ?, review_json = ?
        WHERE id = ?;
        """
        try conn.exec(
            updateSessSQL, finalDate, finalTopic, finalScope, finalStatus.rawValue,
            fb[0], fb[1], fb[2], fb[3], fb[4], finalReviewJSON, sessionId
        )

        let turnsById = Dictionary(uniqueKeysWithValues: exTurns.map { ($0.id, $0) })
        let turnsByKey = Self.indexSpeakingTurnsByKey(exTurns)
        var maxOrderByPart: [Int: Int] = [:]
        for t in exTurns { maxOrderByPart[t.part] = max(maxOrderByPart[t.part] ?? 0, t.turnOrder) }
        try conn.execBatch(Self.upsertSpeakingTurnSQL, items: update.turns.enumerated()) { stmt, pair in
            let idx = pair.offset
            let tu = pair.element
            let keyTrim = (tu.sourceQuestionKey ?? "").trimmed
            let (ex, question) = try Self.resolveSpeakingTurnMatch(
                tu, idx: idx, sessionId: sessionId, existingTurns: exTurns, byId: turnsById, byKey: turnsByKey
            )
            let resolvedPart = ex?.part ?? min(3, max(1, tu.part ?? 1))
            let resolvedOrder: Int
            if let existingOrder = ex?.turnOrder {
                resolvedOrder = existingOrder
            } else if let explicitOrder = tu.turnOrder, explicitOrder > 0 {
                resolvedOrder = explicitOrder
                maxOrderByPart[resolvedPart] = max(maxOrderByPart[resolvedPart] ?? 0, explicitOrder)
            } else {
                let nextOrder = (maxOrderByPart[resolvedPart] ?? 0) + 1
                maxOrderByPart[resolvedPart] = nextOrder
                resolvedOrder = nextOrder
            }
            let finalAnalysisJSON = resolvedTurnAnalyses[idx] ?? ex?.analysisJSON ?? "{}"
            Self.bindSpeakingTurnUpsert(
                stmt, id: ex?.id, sessionId: sessionId,
                part: resolvedPart,
                turnOrder: resolvedOrder,
                sourceKey: !keyTrim.isEmpty ? keyTrim : (ex?.sourceQuestionKey ?? ""), question: question,
                qUrl: Self.preferNonEmpty(tu.questionAudioUrl, fallback: ex?.questionAudioUrl ?? ""),
                qLocal: Self.preferNonEmpty(tu.questionAudioLocalPath, fallback: ex?.questionAudioLocalPath ?? ""),
                qDur: tu.questionAudioDurationSec ?? ex?.questionAudioDurationSec,
                uUrl: Self.preferNonEmpty(tu.userAudioUrl, fallback: ex?.userAudioUrl ?? ""),
                uLocal: Self.preferNonEmpty(tu.userAudioLocalPath, fallback: ex?.userAudioLocalPath ?? ""),
                uDur: tu.userAudioDurationSec ?? ex?.userAudioDurationSec,
                transcript: tu.userTranscript ?? ex?.userTranscript ?? "",
                analysisJSON: finalAnalysisJSON,
                modelText: tu.modelAnswerText ?? ex?.modelAnswerText ?? "",
                modelAudioLocal: Self.preferNonEmpty(tu.modelAnswerAudioLocalPath, fallback: ex?.modelAnswerAudioLocalPath ?? ""),
                modelAudioDur: tu.modelAnswerAudioDurationSec ?? ex?.modelAnswerAudioDurationSec
            )
        }

        guard let refreshed = try fetchSpeakingSessionUnlocked(id: sessionId, on: conn) else {
            throw DatabaseError.invalidData("Speaking session \(sessionId) vanished after update.")
        }
        return SpeakingReviewUpdateResult(
            session: refreshed, turns: try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn),
            turnsUpdated: update.turns.count
        )
    }

    private static let reviewDrillSelectColumnsSQL = """
    id, skill, log_id, question_item_id, writing_submission_id, speaking_session_id,
    speaking_turn_id, sort_order, payload_json, explanation,
    review_status, user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback
    """

    private func readReviewDrillRow(_ r: SQLiteRow) -> ReviewDrillRecord? {
        guard let skill = ReviewDrillSkill(rawValue: r.str(1)) else { return nil }
        let rawPayload = r.str(8)
        return ReviewDrillRecord(
            id: r.i64(0), skill: skill,
            logId: r.optI64(2), questionItemId: r.optI64(3), writingSubmissionId: r.optI64(4),
            speakingSessionId: r.optI64(5), speakingTurnId: r.optI64(6), sortOrder: r.i(7),
            payloadJSON: rawPayload.trimmed.isEmpty ? "{}" : rawPayload, explanation: r.str(9),
            reviewStatus: ReviewDrillStatus(rawValue: r.str(10)) ?? .pending, userAudioLocalPath: r.str(11),
            userAudioDurationSec: r.optDbl(12), userTranscript: r.str(13), agyFeedback: r.str(14)
        )
    }

    private static func reviewDrillWhereClause(for target: ReviewDrillTarget) -> String {
        switch target {
        case .practiceLog: return "log_id IS NOT NULL AND log_id = ?"
        case .writingSubmission: return "writing_submission_id IS NOT NULL AND writing_submission_id = ?"
        case .speakingSession: return "speaking_session_id IS NOT NULL AND speaking_session_id = ?"
        }
    }

    private func fetchReviewDrillsUnlocked(target: ReviewDrillTarget, on conn: SQLiteConnection) throws -> [ReviewDrillRecord] {
        let sql = "SELECT \(Self.reviewDrillSelectColumnsSQL) FROM review_drills WHERE \(Self.reviewDrillWhereClause(for: target)) ORDER BY sort_order ASC, id ASC;"
        return try conn.queryRows(sql, target.recordId, map: readReviewDrillRow)
    }

    public func fetchReviewDrills(target: ReviewDrillTarget) throws -> [ReviewDrillRecord] {
        try cachedRead(
            domains: CacheDomain.reviewDrillsReadDomains,
            lookup: { $0.reviewDrillsByTarget[target] },
            store: { ReadCache.insertBounded($1, forKey: target, into: &$0.reviewDrillsByTarget, limit: ReadCache.maxReviewLogEntries) },
            load: { try fetchReviewDrillsUnlocked(target: target, on: $0) }
        )
    }

    private func fetchReviewDrillProgressUnlocked(
        target: ReviewDrillTarget, knownSkill: ReviewDrillSkill? = nil, on conn: SQLiteConnection
    ) throws -> ReviewDrillProgressSummary {
        let inferred: ReviewDrillSkill? = knownSkill ?? {
            switch target { case .practiceLog: return nil; case .writingSubmission: return .writing; case .speakingSession: return .speaking }
        }()
        let sql = """
        SELECT COUNT(*),
               COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0),
               MIN(skill)
        FROM review_drills WHERE \(Self.reviewDrillWhereClause(for: target));
        """
        guard let row = try conn.queryOne(sql, target.recordId, map: { r in
            ReviewDrillProgressSummary(
                targetType: target.targetType, recordId: target.recordId,
                skill: r.optStr(3).flatMap(ReviewDrillSkill.init(rawValue:)) ?? inferred,
                totalCount: r.i(0), passedCount: r.i(1), submittedCount: r.i(2)
            )
        }) else { return .empty(target: target, skill: inferred) }
        return row
    }

    private func fetchReviewDrillProgressMapUnlocked(
        skill: ReviewDrillSkill, on conn: SQLiteConnection
    ) throws -> [Int64: ReviewDrillProgressSummary] {
        let col: String
        let filterSkill: Bool
        switch skill {
        case .listening, .reading: (col, filterSkill) = ("log_id", true)
        case .writing: (col, filterSkill) = ("writing_submission_id", false)
        case .speaking: (col, filterSkill) = ("speaking_session_id", false)
        }
        let targetType = ReviewDrillTarget.forSkill(skill, recordId: 0).targetType
        let sql = """
        SELECT \(col), COUNT(*),
               COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0)
        FROM review_drills WHERE \(col) IS NOT NULL\(filterSkill ? " AND skill = ?" : "") GROUP BY \(col);
        """
        var map: [Int64: ReviewDrillProgressSummary] = [:]
        let handleRow: (SQLiteRow) -> Void = { r in
            let rid = r.i64(0)
            map[rid] = ReviewDrillProgressSummary(
                targetType: targetType, recordId: rid, skill: skill,
                totalCount: r.i(1), passedCount: r.i(2), submittedCount: r.i(3)
            )
        }
        if filterSkill { try conn.forEachRow(sql, skill.rawValue) { handleRow($0) } }
        else { try conn.forEachRow(sql) { handleRow($0) } }
        return map
    }

    public func fetchReviewDrillProgressMap(skill: ReviewDrillSkill) throws -> [Int64: ReviewDrillProgressSummary] {
        try cachedRead(
            domains: CacheDomain.reviewDrillsReadDomains,
            lookup: { $0.reviewDrillProgressMap[skill] },
            store: { $0.reviewDrillProgressMap[skill] = $1 },
            load: { try fetchReviewDrillProgressMapUnlocked(skill: skill, on: $0) }
        )
    }

    public func fetchReviewDrillProgressMap(forSkill skill: Skill) throws -> [Int64: ReviewDrillProgressSummary] {
        try fetchReviewDrillProgressMap(skill: ReviewDrillSkill(skill))
    }

    private struct ResolvedDrillTargetContext {
        let skill: ReviewDrillSkill, alignment: ReviewDrillAlignmentContext
        let title: String, practicedDate: String, isGraded: Bool, wrongOrGuessedCount: Int?
    }
    private struct SpeakingTurnDrillMeta {
        let part: Int, examinerQuestion: String, modelAnswerText: String, originalUserTranscript: String
    }

    private func enrichSpeakingDrills(_ drills: [ReviewDrillRecord], turnMetaById: [Int64: SpeakingTurnDrillMeta]) -> [ReviewDrillRecord] {
        drills.map { drill in
            guard drill.skill == .speaking else { return drill }
            let turn = drill.speakingTurnId.flatMap { turnMetaById[$0] }
            let trimmedAudio = drill.userAudioLocalPath.trimmed
            let existingURL = trimmedAudio.isEmpty ? nil : attachmentStore.existingFileURL(forRelativePath: trimmedAudio)
            let absPath = trimmedAudio.isEmpty ? nil : (existingURL ?? attachmentStore.resolveAbsoluteURL(forRelativePath: trimmedAudio))?.path
            return drill.withSpeakingContext(ReviewDrillSpeakingContext(
                speakingTurnPart: turn?.part, examinerQuestion: turn?.examinerQuestion ?? "",
                modelAnswerText: turn?.modelAnswerText ?? "", originalUserTranscript: turn?.originalUserTranscript ?? "",
                userAudioAbsPath: absPath, userAudioExists: existingURL != nil
            ))
        }
    }

    private func loadDrillTargetContextUnlocked(target: ReviewDrillTarget, on conn: SQLiteConnection) throws -> ResolvedDrillTargetContext {
        switch target {
        case .practiceLog(let logId):
            guard let row = try conn.queryOne(
                "SELECT skill, test_name, practiced_date FROM practice_logs WHERE id = ? LIMIT 1;", logId,
                map: { ($0.str(0), $0.str(1), $0.str(2)) }
            ) else { throw DatabaseError.invalidData("Practice log \(logId) not found.") }
            guard let skill = ReviewDrillSkill(rawValue: row.0), skill == .listening || skill == .reading else {
                throw DatabaseError.invalidData("Practice log \(logId) has skill '\(row.0)'; use writing_submission or speaking_session target instead.")
            }
            var qItemIds = Set<Int64>(), wrongOrGuessed = 0, reviewed = 0
            try conn.forEachRow(
                "SELECT id, is_correct, is_guessed, agy_error_type, agy_diagnosis, evidence_anchor_json FROM question_items WHERE log_id = ?;",
                logId
            ) { r in
                qItemIds.insert(r.i64(0))
                if !r.bool(1) || r.bool(2) {
                    wrongOrGuessed += 1
                    let anchor = r.str(5).trimmed
                    if !r.str(3).trimmed.isEmpty || !r.str(4).trimmed.isEmpty || (!anchor.isEmpty && anchor != "{}") { reviewed += 1 }
                }
            }
            let blocksByPart: [Int: [ContentBlock]]? = skill == .reading
                ? Dictionary(uniqueKeysWithValues: try fetchPracticeMaterialsUnlocked(logId: logId, on: conn).map { ($0.part, $0.contentBlocks) })
                : nil
            return ResolvedDrillTargetContext(
                skill: skill, alignment: ReviewDrillAlignmentContext(contentBlocksByPart: blocksByPart, validQuestionItemIds: qItemIds),
                title: row.1, practicedDate: row.2, isGraded: reviewed > 0, wrongOrGuessedCount: wrongOrGuessed
            )
        case .writingSubmission(let subId):
            guard let row = try conn.queryOne(
                "SELECT test_name, essay_text, status, review_json, practiced_date FROM writing_submissions WHERE id = ? LIMIT 1;", subId,
                map: { ($0.str(0), $0.str(1), $0.str(2), $0.str(3), $0.str(4)) }
            ) else { throw DatabaseError.invalidData("Writing submission \(subId) not found.") }
            let revTrim = row.3.trimmed
            return ResolvedDrillTargetContext(
                skill: .writing, alignment: ReviewDrillAlignmentContext(essayText: row.1),
                title: row.0.trimmed.isEmpty ? "Writing #\(subId)" : row.0, practicedDate: row.4,
                isGraded: row.2 == WritingStatus.graded.rawValue || (!revTrim.isEmpty && revTrim != "{}"), wrongOrGuessedCount: nil
            )
        case .speakingSession(let sessId):
            guard let row = try conn.queryOne(
                "SELECT topic_title, practiced_date, status, review_json FROM speaking_sessions WHERE id = ? LIMIT 1;", sessId,
                map: { ($0.str(0), $0.str(1), $0.str(2), $0.str(3)) }
            ) else { throw DatabaseError.invalidData("Speaking session \(sessId) not found.") }
            var turnIds = Set<Int64>(), hasAnalyzed = false
            try conn.forEachRow("SELECT id, analysis_json FROM speaking_turns WHERE session_id = ?;", sessId) { r in
                turnIds.insert(r.i64(0))
                let a = r.str(1).trimmed
                if !a.isEmpty && a != "{}" { hasAnalyzed = true }
            }
            let revTrim = row.3.trimmed
            return ResolvedDrillTargetContext(
                skill: .speaking, alignment: ReviewDrillAlignmentContext(validSpeakingTurnIds: turnIds),
                title: row.0, practicedDate: row.1,
                isGraded: row.2 == SpeakingStatus.graded.rawValue || (!revTrim.isEmpty && revTrim != "{}") || hasAnalyzed,
                wrongOrGuessedCount: nil
            )
        }
    }

    public func preflightReviewDrills(target: ReviewDrillTarget, drills: [ReviewDrillDraft]) throws -> [String] {
        try performReadTx { conn in
            let resolved = try loadDrillTargetContextUnlocked(target: target, on: conn)
            var errors: [String] = [], seenTurnIds = Set<Int64>()
            for (idx, draft) in drills.enumerated() {
                let sortOrder = draft.sortOrder ?? idx
                errors.append(contentsOf: draft.validateAlignment(expectedSkill: resolved.skill, context: resolved.alignment)
                    .map { "drill[\(idx)] (sort=\(sortOrder)): \($0)" })
                if resolved.skill == .speaking, let tid = draft.speakingTurnId, !seenTurnIds.insert(tid).inserted {
                    errors.append("drill[\(idx)] (sort=\(sortOrder)): duplicate speaking_turn_id \(tid) (at most 1 drill per speaking_turn)")
                }
            }
            return errors
        }
    }

    @discardableResult
    public func syncReviewDrills(
        target: ReviewDrillTarget, drills: [ReviewDrillDraft], strict: Bool = true, resetProgress: Bool = false
    ) throws -> ReviewDrillSyncResult {
        let touchesAudio: Bool = { if case .speakingSession = target { return true }; return false }()
        return try performWriteTx(invalidating: .reviewDrills, invalidateAttachments: touchesAudio) { conn in
            try syncReviewDrillsUnlocked(target: target, drills: drills, strict: strict, resetProgress: resetProgress, on: conn)
        }
    }

    private struct PreparedReviewDrillRow {
        let skill: ReviewDrillSkill, drillKind: ReviewDrillKind
        let logId: Int64?, questionItemId: Int64?, writingSubmissionId: Int64?, speakingSessionId: Int64?, speakingTurnId: Int64?
        let sortOrder: Int, payloadJSON: String, signature: String, explanation: String
    }
    private struct ReviewDrillSemanticKey: Hashable { let sortOrder: Int, speakingTurnId: Int64?, signature: String }

    private func syncReviewDrillsUnlocked(
        target: ReviewDrillTarget, drills: [ReviewDrillDraft], strict: Bool, resetProgress: Bool, on conn: SQLiteConnection
    ) throws -> ReviewDrillSyncResult {
        let resolved = try loadDrillTargetContextUnlocked(target: target, on: conn)
        let skill = resolved.skill, expectedKind = skill.expectedDrillKind
        var prepared: [PreparedReviewDrillRow] = [], alignmentErrors: [String] = [], seenTurnIds = Set<Int64>()
        prepared.reserveCapacity(drills.count)

        for (idx, draft) in drills.enumerated() {
            let sortOrder = draft.sortOrder ?? idx
            if let s = draft.skill, s != skill {
                throw DatabaseError.invalidData("drill[\(idx)] skill '\(s.rawValue)' does not match target skill '\(skill.rawValue)'.")
            }
            if let k = draft.drillKind, k != expectedKind {
                throw DatabaseError.invalidData("drill[\(idx)] drill_kind '\(k.rawValue)' does not match expected '\(expectedKind.rawValue)'.")
            }
            if skill == .writing && (draft.questionItemId != nil || draft.speakingTurnId != nil) {
                throw DatabaseError.invalidData("drill[\(idx)] writing drill cannot set question_item_id or speaking_turn_id.")
            }
            if (skill == .listening || skill == .reading) && draft.speakingTurnId != nil {
                throw DatabaseError.invalidData("drill[\(idx)] \(skill.rawValue) drill cannot set speaking_turn_id.")
            }
            if skill == .speaking && draft.questionItemId != nil {
                throw DatabaseError.invalidData("drill[\(idx)] speaking drill cannot set question_item_id.")
            }
            if let qid = draft.questionItemId, let validQ = resolved.alignment.validQuestionItemIds, !validQ.contains(qid) {
                throw DatabaseError.invalidData("drill[\(idx)] question_item_id \(qid) does not belong to practice_log \(target.recordId).")
            }
            if skill == .speaking {
                guard let tid = draft.speakingTurnId else {
                    throw DatabaseError.invalidData("drill[\(idx)] speaking drill requires a non-null speaking_turn_id.")
                }
                if let validT = resolved.alignment.validSpeakingTurnIds, !validT.contains(tid) {
                    throw DatabaseError.invalidData("drill[\(idx)] speaking_turn_id \(tid) does not belong to speaking_session \(target.recordId).")
                }
                if !seenTurnIds.insert(tid).inserted {
                    throw DatabaseError.invalidData("drill[\(idx)] duplicate speaking_turn_id \(tid): each speaking_turn supports at most 1 drill.")
                }
            }
            let payloadJSON = try draft.resolvedPayloadJSON(expectedKind: expectedKind)
            let sig = ReviewDrillAlignmentValidation.canonicalPayloadSignature(kind: expectedKind, rawJSON: payloadJSON)
            alignmentErrors.append(contentsOf: draft.validateAlignment(expectedSkill: skill, context: resolved.alignment)
                .map { "drill[\(idx)] (sort=\(sortOrder)): \($0)" })
            prepared.append(PreparedReviewDrillRow(
                skill: skill, drillKind: expectedKind,
                logId: (skill == .listening || skill == .reading) ? target.recordId : nil,
                questionItemId: draft.questionItemId,
                writingSubmissionId: skill == .writing ? target.recordId : nil,
                speakingSessionId: skill == .speaking ? target.recordId : nil,
                speakingTurnId: draft.speakingTurnId, sortOrder: sortOrder,
                payloadJSON: payloadJSON, signature: sig, explanation: draft.explanation.trimmed
            ))
        }
        if strict && !alignmentErrors.isEmpty {
            throw DatabaseError.invalidData("Review drill alignment validation failed (\(alignmentErrors.count) error(s)): " + alignmentErrors.joined(separator: "; "))
        }

        let existing = try fetchReviewDrillsUnlocked(target: target, on: conn)
        let insertSQL = """
        INSERT INTO review_drills (
            skill, log_id, question_item_id, writing_submission_id, speaking_session_id, speaking_turn_id,
            sort_order, payload_json, explanation, review_status, user_audio_local_path, user_audio_duration_sec,
            user_transcript, agy_feedback
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', '', NULL, '', '');
        """
        let updateSQL = """
        UPDATE review_drills SET question_item_id = ?, speaking_turn_id = ?, payload_json = ?, explanation = ? WHERE id = ?;
        """
        func insertRows(_ rows: [PreparedReviewDrillRow]) throws {
            guard !rows.isEmpty else { return }
            try conn.execBatch(insertSQL, items: rows) { stmt, item in
                bindParams(
                    stmt, item.skill.rawValue, item.logId, item.questionItemId,
                    item.writingSubmissionId, item.speakingSessionId, item.speakingTurnId, item.sortOrder,
                    item.payloadJSON, item.explanation
                )
            }
        }

        var insertedCount = 0, updatedCount = 0, deletedCount = 0, preservedPassedCount = 0
        if resetProgress {
            if !existing.isEmpty {
                try conn.exec("DELETE FROM review_drills WHERE \(Self.reviewDrillWhereClause(for: target));", target.recordId)
                deletedCount = existing.count
            }
            try insertRows(prepared)
            insertedCount = prepared.count
        } else {
            var buckets: [ReviewDrillSemanticKey: [ReviewDrillRecord]] = [:]
            for row in existing {
                buckets[.init(sortOrder: row.sortOrder, speakingTurnId: row.speakingTurnId, signature: row.canonicalPayloadSignature()), default: []].append(row)
            }
            var matchedIds = Set<Int64>(), toInsert: [PreparedReviewDrillRow] = [], toUpdate: [(id: Int64, item: PreparedReviewDrillRow)] = []
            for item in prepared {
                let key = ReviewDrillSemanticKey(sortOrder: item.sortOrder, speakingTurnId: item.speakingTurnId, signature: item.signature)
                if var list = buckets[key], !list.isEmpty {
                    let reused = list.removeFirst()
                    buckets[key] = list
                    matchedIds.insert(reused.id)
                    if reused.isPassed { preservedPassedCount += 1 }
                    if reused.questionItemId != item.questionItemId || reused.speakingTurnId != item.speakingTurnId
                        || reused.payloadJSON != item.payloadJSON || reused.explanation != item.explanation
                    { toUpdate.append((reused.id, item)) }
                } else { toInsert.append(item) }
            }
            let toDeleteIds = existing.map(\.id).filter { !matchedIds.contains($0) }
            if !toDeleteIds.isEmpty {
                try conn.execBatch("DELETE FROM review_drills WHERE id = ?;", items: toDeleteIds) { bindParams($0, $1) }
                deletedCount = toDeleteIds.count
            }
            if !toUpdate.isEmpty {
                try conn.execBatch(updateSQL, items: toUpdate) { stmt, pair in
                    bindParams(stmt, pair.item.questionItemId, pair.item.speakingTurnId, pair.item.payloadJSON, pair.item.explanation, pair.id)
                }
                updatedCount = toUpdate.count
            }
            try insertRows(toInsert)
            insertedCount = toInsert.count
        }

        let synced = try fetchReviewDrillsUnlocked(target: target, on: conn)
        let progress = try fetchReviewDrillProgressUnlocked(target: target, knownSkill: skill, on: conn)
        ObsLog.drills.info(
            "Synced review_drills target=\(target.targetType, privacy: .public)#\(target.recordId) skill=\(skill.rawValue, privacy: .public) total=\(synced.count) ins=\(insertedCount) upd=\(updatedCount) del=\(deletedCount) preservedPassed=\(preservedPassedCount) reset=\(resetProgress)"
        )
        return ReviewDrillSyncResult(
            targetType: target.targetType, recordId: target.recordId, skill: skill, totalCount: synced.count,
            insertedCount: insertedCount, updatedCount: updatedCount, deletedCount: deletedCount,
            preservedPassedCount: preservedPassedCount, resetProgress: resetProgress,
            alignmentErrors: alignmentErrors, progress: progress, drills: synced
        )
    }

    @discardableResult
    public func recordReviewDrillAttempt(drillID: Int64, passed: Bool) throws -> ReviewDrillRecord {
        try performWriteTx(invalidating: .reviewDrills) { conn in
            let sql = passed
                ? "UPDATE review_drills SET review_status = 'passed' WHERE id = ? RETURNING \(Self.reviewDrillSelectColumnsSQL);"
                : "UPDATE review_drills SET review_status = CASE WHEN review_status = 'passed' THEN 'passed' ELSE 'retry' END WHERE id = ? RETURNING \(Self.reviewDrillSelectColumnsSQL);"
            guard let updated = try conn.queryOne(sql, drillID, map: readReviewDrillRow) ?? nil else {
                throw DatabaseError.invalidData("Review drill \(drillID) not found.")
            }
            return updated
        }
    }

    @discardableResult
    public func submitSpokenReviewDrillRecording(
        drillID: Int64, audioLocalPath: String, audioDurationSec: Double? = nil
    ) throws -> ReviewDrillRecord {
        guard let cleanPath = DataDomainUtil.nonEmpty(audioLocalPath) else {
            throw DatabaseError.invalidData("audioLocalPath must not be empty.")
        }
        let cleanDuration = audioDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        return try performWriteTx(invalidating: .reviewDrills, invalidateAttachments: true) { conn in
            guard let existing = try conn.queryOne(
                "SELECT \(Self.reviewDrillSelectColumnsSQL) FROM review_drills WHERE id = ? LIMIT 1;", drillID, map: readReviewDrillRow
            ) ?? nil else { throw DatabaseError.invalidData("Review drill \(drillID) not found.") }
            guard existing.drillKind == .spokenRetell else {
                throw DatabaseError.invalidData("Review drill \(drillID) has drill_kind '\(existing.drillKind.rawValue)'; expected 'spoken_retell'.")
            }
            let updateSQL = """
            UPDATE review_drills SET review_status = 'submitted', user_audio_local_path = ?, user_audio_duration_sec = ?
            WHERE id = ? RETURNING \(Self.reviewDrillSelectColumnsSQL);
            """
            guard let updated = try conn.queryOne(updateSQL, cleanPath, cleanDuration, drillID, map: readReviewDrillRow) ?? nil else {
                throw DatabaseError.invalidData("Review drill \(drillID) not found after update.")
            }
            ObsLog.drills.info(
                "Submitted spoken_retell recording drill#\(drillID) session=\(updated.speakingSessionId ?? 0) duration=\(cleanDuration ?? 0, format: .fixed(precision: 2))s"
            )
            return updated
        }
    }

    @discardableResult
    public func gradeReviewDrills(grades: [ReviewDrillGradeInput]) throws -> ReviewDrillGradeResult {
        guard !grades.isEmpty else { throw DatabaseError.invalidData("grades must not be empty.") }
        var seenIds = Set<Int64>()
        var normalizedGrades: [(drillId: Int64, passed: Bool, transcript: String, feedback: String)] = []
        normalizedGrades.reserveCapacity(grades.count)
        for (idx, g) in grades.enumerated() {
            guard seenIds.insert(g.drillId).inserted else {
                throw DatabaseError.invalidData("grades[\(idx)] contains duplicate drill_id \(g.drillId).")
            }
            guard let transcript = DataDomainUtil.nonEmpty(g.userTranscript) else {
                throw DatabaseError.invalidData("grades[\(idx)] (drill#\(g.drillId)) requires non-empty user_transcript.")
            }
            guard let feedback = DataDomainUtil.nonEmpty(g.agyFeedback) else {
                throw DatabaseError.invalidData("grades[\(idx)] (drill#\(g.drillId)) requires non-empty agy_feedback.")
            }
            normalizedGrades.append((g.drillId, g.passed, transcript, feedback))
        }

        return try performWriteTx(invalidating: .reviewDrills) { conn in
            var existingById: [Int64: (drillKind: ReviewDrillKind, hasAudio: Bool)] = [:]
            existingById.reserveCapacity(normalizedGrades.count)
            let placeholders = Array(repeating: "?", count: normalizedGrades.count).joined(separator: ",")
            try conn.forEachRow(
                "SELECT id, skill, user_audio_local_path FROM review_drills WHERE id IN (\(placeholders));",
                normalizedGrades.map(\.drillId), cacheable: false
            ) { r in
                if let skill = ReviewDrillSkill(rawValue: r.str(1)) {
                    existingById[r.i64(0)] = (skill.expectedDrillKind, !r.str(2).trimmed.isEmpty)
                }
            }
            for item in normalizedGrades {
                guard let existing = existingById[item.drillId] else {
                    throw DatabaseError.invalidData("Review drill \(item.drillId) not found.")
                }
                guard existing.drillKind == .spokenRetell else {
                    throw DatabaseError.invalidData("Review drill \(item.drillId) has drill_kind '\(existing.drillKind.rawValue)'; only 'spoken_retell' drills can be graded.")
                }
                guard existing.hasAudio else {
                    throw DatabaseError.invalidData("Review drill \(item.drillId) has no submitted audio recording (user_audio_local_path is empty).")
                }
            }

            let updateSQL = """
            UPDATE review_drills SET review_status = ?, user_transcript = ?, agy_feedback = ?
            WHERE id = ? RETURNING \(Self.reviewDrillSelectColumnsSQL);
            """
            var gradedDrills: [ReviewDrillRecord] = [], affectedSessionIds: [Int64] = [], seenSessionIds = Set<Int64>()
            gradedDrills.reserveCapacity(normalizedGrades.count)
            for item in normalizedGrades {
                guard let updated = try conn.queryOne(
                    updateSQL, (item.passed ? ReviewDrillStatus.passed : .retry).rawValue,
                    item.transcript, item.feedback, item.drillId, map: readReviewDrillRow
                ) ?? nil else { throw DatabaseError.invalidData("Review drill \(item.drillId) not found after grading.") }
                gradedDrills.append(updated)
                if let sid = updated.speakingSessionId, seenSessionIds.insert(sid).inserted { affectedSessionIds.append(sid) }
            }

            let sessionProgress: [ReviewDrillProgressSummary]
            if affectedSessionIds.count <= 1 {
                sessionProgress = try affectedSessionIds.map { try fetchReviewDrillProgressUnlocked(target: .speakingSession($0), knownSkill: .speaking, on: conn) }
            } else {
                let spMap = try fetchReviewDrillProgressMapUnlocked(skill: .speaking, on: conn)
                sessionProgress = affectedSessionIds.map { spMap[$0] ?? .empty(target: .speakingSession($0), skill: .speaking) }
            }
            let result = ReviewDrillGradeResult(drills: gradedDrills, sessionProgress: sessionProgress)
            ObsLog.drills.info(
                "Graded review_drills count=\(result.gradedCount) passed=\(result.passedCount) retry=\(result.retryCount) sessions=\(affectedSessionIds.count)"
            )
            return result
        }
    }

    private func buildInspectDrillItem(
        skill: ReviewDrillSkill, targetType: String, recordId: Int64, title: String, practicedDate: String,
        isGraded: Bool, wrongOrGuessedCount: Int?, drills: [ReviewDrillRecord],
        context: ReviewDrillAlignmentContext?, speakingTurnMeta: [Int64: SpeakingTurnDrillMeta],
        includeDrillsWhenNotSubmittedOnly: Bool, submittedOnly: Bool,
        allAlignmentErrors: inout [String]?
    ) -> ReviewDrillInspectItem {
        var errors: [String] = []
        if !drills.isEmpty, let ctx = context {
            var seenTurnIds = Set<Int64>()
            for d in drills {
                let dErrs = d.validateAlignment(context: ctx)
                for msg in dErrs {
                    errors.append("drill#\(d.id) (sort=\(d.sortOrder)): \(msg)")
                    allAlignmentErrors?.append("\(targetType)#\(recordId) drill#\(d.id): \(msg)")
                }
                if skill == .speaking, let tid = d.speakingTurnId, !seenTurnIds.insert(tid).inserted {
                    let dup = "duplicate speaking_turn_id \(tid) (at most 1 drill per speaking_turn)"
                    errors.append("drill#\(d.id) (sort=\(d.sortOrder)): \(dup)")
                    allAlignmentErrors?.append("\(targetType)#\(recordId) drill#\(d.id): \(dup)")
                }
            }
        }
        var passedCount = 0, submittedCount = 0
        for d in drills {
            if d.isPassed { passedCount += 1 }
            else if d.reviewStatus == .submitted { submittedCount += 1 }
        }
        let missingDrills = (skill == .listening || skill == .reading)
            ? (isGraded && (wrongOrGuessedCount ?? 0) > 0 && drills.isEmpty) : (isGraded && drills.isEmpty)
        let selected: [ReviewDrillRecord] = submittedOnly
            ? drills.filter { $0.reviewStatus == .submitted }
            : (includeDrillsWhenNotSubmittedOnly ? drills : [])
        let outputDrills = (skill == .speaking && !selected.isEmpty)
            ? enrichSpeakingDrills(selected, turnMetaById: speakingTurnMeta) : selected
        return ReviewDrillInspectItem(
            skill: skill, targetType: targetType, recordId: recordId, title: title, practicedDate: practicedDate,
            isGraded: isGraded, wrongOrGuessedCount: wrongOrGuessedCount, totalCount: drills.count,
            passedCount: passedCount, submittedCount: submittedCount, isMissingDrills: missingDrills,
            alignmentErrors: errors, drills: outputDrills
        )
    }

    public func inspectReviewDrills(
        skill: ReviewDrillSkill? = nil, target: ReviewDrillTarget? = nil, pendingOnly: Bool = false, submittedOnly: Bool = false
    ) throws -> ReviewDrillInspectReport {
        try performReadTx { conn in
            func makeReport(
                skillFilter: ReviewDrillSkill?, targetType: String?, recordId: Int64?,
                scanned: [ReviewDrillInspectItem], alignmentErrors: [String]
            ) -> ReviewDrillInspectReport {
                var withDrills = 0, passedRecs = 0, pendingRecs = 0, totalD = 0, passedD = 0, submittedD = 0
                var missing: [ReviewDrillInspectItem] = [], visible: [ReviewDrillInspectItem] = []
                for it in scanned {
                    if it.totalCount > 0 { withDrills += 1 }
                    if it.isRecordPassed { passedRecs += 1 } else if it.totalCount > 0 { pendingRecs += 1 }
                    totalD += it.totalCount; passedD += it.passedCount; submittedD += it.submittedCount
                    if it.isMissingDrills { missing.append(it) }
                    let okSub = !submittedOnly || !it.drills.isEmpty
                    let okPend = !pendingOnly || (it.isMissingDrills || (it.totalCount > 0 && !it.isRecordPassed) || !it.alignmentErrors.isEmpty)
                    if okSub && okPend { visible.append(it) }
                }
                return ReviewDrillInspectReport(
                    skillFilter: skillFilter, targetType: targetType, recordId: recordId,
                    pendingOnly: pendingOnly, submittedOnly: submittedOnly, scannedRecordCount: scanned.count,
                    totalRecordsWithDrills: withDrills, passedRecordCount: passedRecs, pendingRecordCount: pendingRecs,
                    missingDrillsRecordCount: missing.count, totalDrillCount: totalD, totalPassedDrillCount: passedD,
                    totalSubmittedDrillCount: submittedD, alignmentErrors: alignmentErrors,
                    missingDrillsRecords: missing, items: visible
                )
            }

            if let target {
                let resolved = try loadDrillTargetContextUnlocked(target: target, on: conn)
                if let skill, resolved.skill != skill {
                    throw DatabaseError.invalidData("Target \(target.targetType)#\(target.recordId) has skill '\(resolved.skill.rawValue)', expected '\(skill.rawValue)'.")
                }
                let drills = try fetchReviewDrillsUnlocked(target: target, on: conn)
                var turnMeta: [Int64: SpeakingTurnDrillMeta] = [:]
                if resolved.skill == .speaking {
                    try conn.forEachRow(
                        "SELECT id, part, examiner_question, model_answer_text, user_transcript FROM speaking_turns WHERE session_id = ?;",
                        target.recordId
                    ) { turnMeta[$0.i64(0)] = SpeakingTurnDrillMeta(part: $0.i(1), examinerQuestion: $0.str(2), modelAnswerText: $0.str(3), originalUserTranscript: $0.str(4)) }
                }
                var unusedAll: [String]? = nil
                let item = buildInspectDrillItem(
                    skill: resolved.skill, targetType: target.targetType, recordId: target.recordId,
                    title: resolved.title, practicedDate: resolved.practicedDate, isGraded: resolved.isGraded,
                    wrongOrGuessedCount: resolved.wrongOrGuessedCount, drills: drills, context: resolved.alignment,
                    speakingTurnMeta: turnMeta, includeDrillsWhenNotSubmittedOnly: true, submittedOnly: submittedOnly,
                    allAlignmentErrors: &unusedAll
                )
                return makeReport(skillFilter: skill ?? resolved.skill, targetType: target.targetType, recordId: target.recordId, scanned: [item], alignmentErrors: item.alignmentErrors)
            }

            let targetSkills = skill.map { [$0] } ?? ReviewDrillSkill.allCases
            var byLog: [Int64: [ReviewDrillRecord]] = [:], byWriting: [Int64: [ReviewDrillRecord]] = [:], bySpeaking: [Int64: [ReviewDrillRecord]] = [:]
            let bucketRow: (SQLiteRow) -> Void = { r in
                guard let d = self.readReviewDrillRow(r) else { return }
                if let lid = d.logId { byLog[lid, default: []].append(d) }
                else if let wid = d.writingSubmissionId { byWriting[wid, default: []].append(d) }
                else if let sid = d.speakingSessionId { bySpeaking[sid, default: []].append(d) }
            }
            if let skill {
                try conn.forEachRow("SELECT \(Self.reviewDrillSelectColumnsSQL) FROM review_drills WHERE skill = ? ORDER BY sort_order ASC, id ASC;", skill.rawValue) { bucketRow($0) }
            } else {
                try conn.forEachRow("SELECT \(Self.reviewDrillSelectColumnsSQL) FROM review_drills ORDER BY sort_order ASC, id ASC;") { bucketRow($0) }
            }

            var scanned: [ReviewDrillInspectItem] = [], allErrors: [String]? = []
            for sk in targetSkills {
                switch sk {
                case .listening, .reading:
                    var wrongStats: [Int64: (wrongOrGuessed: Int, reviewed: Int)] = [:]
                    try conn.forEachRow(
                        """
                        SELECT qi.log_id, COUNT(*),
                               SUM(CASE WHEN TRIM(qi.agy_error_type) != '' OR TRIM(qi.agy_diagnosis) != ''
                                          OR (TRIM(qi.evidence_anchor_json) != '' AND TRIM(qi.evidence_anchor_json) != '{}')
                                        THEN 1 ELSE 0 END)
                        FROM question_items qi INNER JOIN practice_logs pl ON pl.id = qi.log_id
                        WHERE pl.attempt_status = 'active' AND pl.skill = ? AND (qi.is_correct = 0 OR qi.is_guessed = 1) GROUP BY qi.log_id;
                        """, sk.rawValue
                    ) { wrongStats[$0.i64(0)] = ($0.i(1), $0.i(2)) }
                    let logs: [(id: Int64, title: String, date: String)] = try conn.queryRows(
                        "SELECT id, test_name, practiced_date FROM practice_logs WHERE attempt_status = 'active' AND skill = ? ORDER BY practiced_date DESC, id DESC;", sk.rawValue
                    ) { ($0.i64(0), $0.str(1), $0.str(2)) }
                    let withDrills = logs.map(\.id).filter { !(byLog[$0]?.isEmpty ?? true) }
                    var qItemIdsByLog: [Int64: Set<Int64>] = [:], blocksByLogPart: [Int64: [Int: [ContentBlock]]] = [:]
                    if !withDrills.isEmpty {
                        qItemIdsByLog.reserveCapacity(withDrills.count)
                        for off in stride(from: 0, to: withDrills.count, by: 400) {
                            let slice = Array(withDrills[off..<min(off + 400, withDrills.count)])
                            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
                            try conn.forEachRow("SELECT log_id, id FROM question_items WHERE log_id IN (\(ph));", slice, cacheable: false) {
                                qItemIdsByLog[$0.i64(0), default: []].insert($0.i64(1))
                            }
                            if sk == .reading {
                                try conn.forEachRow("SELECT log_id, part, content_blocks_json FROM practice_materials WHERE log_id IN (\(ph));", slice, cacheable: false) {
                                    blocksByLogPart[$0.i64(0), default: [:]][$0.i(1)] = PracticeMaterial.decodeContentBlocks(from: $0.str(2))
                                }
                            }
                        }
                    }
                    for log in logs {
                        let drills = byLog[log.id] ?? [], st = wrongStats[log.id] ?? (0, 0)
                        let ctx = drills.isEmpty ? nil : ReviewDrillAlignmentContext(
                            contentBlocksByPart: sk == .reading ? (blocksByLogPart[log.id] ?? [:]) : nil,
                            validQuestionItemIds: qItemIdsByLog[log.id] ?? []
                        )
                        scanned.append(buildInspectDrillItem(
                            skill: sk, targetType: "practice_log", recordId: log.id, title: log.title, practicedDate: log.date,
                            isGraded: st.reviewed > 0 || !drills.isEmpty, wrongOrGuessedCount: st.wrongOrGuessed,
                            drills: drills, context: ctx, speakingTurnMeta: [:],
                            includeDrillsWhenNotSubmittedOnly: false, submittedOnly: submittedOnly, allAlignmentErrors: &allErrors
                        ))
                    }
                case .writing:
                    let subs: [(id: Int64, title: String, essay: String, status: String, reviewJSON: String, date: String)] = try conn.queryRows(
                        "SELECT id, test_name, essay_text, status, review_json, practiced_date FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
                    ) { ($0.i64(0), $0.str(1), $0.str(2), $0.str(3), $0.str(4), $0.str(5)) }
                    for sub in subs {
                        let drills = byWriting[sub.id] ?? [], revTrim = sub.reviewJSON.trimmed
                        let isGraded = sub.status == WritingStatus.graded.rawValue || (!revTrim.isEmpty && revTrim != "{}") || !drills.isEmpty
                        scanned.append(buildInspectDrillItem(
                            skill: .writing, targetType: "writing_submission", recordId: sub.id,
                            title: sub.title.trimmed.isEmpty ? "Writing #\(sub.id)" : sub.title, practicedDate: sub.date,
                            isGraded: isGraded, wrongOrGuessedCount: nil, drills: drills,
                            context: drills.isEmpty ? nil : ReviewDrillAlignmentContext(essayText: sub.essay),
                            speakingTurnMeta: [:], includeDrillsWhenNotSubmittedOnly: false, submittedOnly: submittedOnly,
                            allAlignmentErrors: &allErrors
                        ))
                    }
                case .speaking:
                    var turnIdsBySession: [Int64: Set<Int64>] = [:], analyzed = Set<Int64>(), turnMeta: [Int64: SpeakingTurnDrillMeta] = [:]
                    try conn.forEachRow("SELECT id, session_id, part, examiner_question, model_answer_text, user_transcript, analysis_json FROM speaking_turns;") { r in
                        let tid = r.i64(0), sid = r.i64(1)
                        turnIdsBySession[sid, default: []].insert(tid)
                        turnMeta[tid] = SpeakingTurnDrillMeta(part: r.i(2), examinerQuestion: r.str(3), modelAnswerText: r.str(4), originalUserTranscript: r.str(5))
                        let a = r.str(6).trimmed
                        if !a.isEmpty && a != "{}" { analyzed.insert(sid) }
                    }
                    let sessions: [(id: Int64, title: String, date: String, status: String, reviewJSON: String)] = try conn.queryRows(
                        "SELECT id, topic_title, practiced_date, status, review_json FROM speaking_sessions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
                    ) { ($0.i64(0), $0.str(1), $0.str(2), $0.str(3), $0.str(4)) }
                    for sess in sessions {
                        let drills = bySpeaking[sess.id] ?? [], revTrim = sess.reviewJSON.trimmed
                        let isGraded = sess.status == SpeakingStatus.graded.rawValue || (!revTrim.isEmpty && revTrim != "{}") || analyzed.contains(sess.id) || !drills.isEmpty
                        scanned.append(buildInspectDrillItem(
                            skill: .speaking, targetType: "speaking_session", recordId: sess.id, title: sess.title, practicedDate: sess.date,
                            isGraded: isGraded, wrongOrGuessedCount: nil, drills: drills,
                            context: drills.isEmpty ? nil : ReviewDrillAlignmentContext(validSpeakingTurnIds: turnIdsBySession[sess.id] ?? []),
                            speakingTurnMeta: turnMeta, includeDrillsWhenNotSubmittedOnly: false, submittedOnly: submittedOnly,
                            allAlignmentErrors: &allErrors
                        ))
                    }
                }
            }
            return makeReport(skillFilter: skill, targetType: nil, recordId: nil, scanned: scanned, alignmentErrors: allErrors ?? [])
        }
    }

    private func readSpeakingSessionRow(_ r: SQLiteRow) -> SpeakingSession {
        let rawReview = r.str(10)
        return SpeakingSession(
            id: r.i64(0), practicedDate: r.str(1), topicTitle: r.str(2), partScope: r.str(3),
            status: SpeakingStatus(rawValue: r.str(4)) ?? .recorded,
            bandOverall: r.optDbl(5), fcScore: r.optDbl(6), lrScore: r.optDbl(7), graScore: r.optDbl(8), pScore: r.optDbl(9),
            reviewJSON: rawReview.trimmed.isEmpty ? "{}" : rawReview,
            captureFingerprint: r.str(11), sourceUrl: r.str(12),
            canonicalTestKey: r.str(13), canonicalUnitKey: r.str(14), sourceEntityId: r.str(15),
            attemptStatus: AttemptStatus(rawValue: r.str(16)) ?? .active,
            coveredParts: Self.decodePartsMask(r.i(17))
        )
    }

    private func readSpeakingTurnRow(_ r: SQLiteRow) -> SpeakingTurn {
        let rawAnalysis = r.str(13)
        return SpeakingTurn(
            id: r.i64(0), sessionId: r.i64(1), part: r.i(2), turnOrder: r.i(3),
            sourceQuestionKey: r.str(4), examinerQuestion: r.str(5),
            questionAudioUrl: r.str(6), questionAudioLocalPath: r.str(7), questionAudioDurationSec: r.optDbl(8),
            userAudioUrl: r.str(9), userAudioLocalPath: r.str(10), userAudioDurationSec: r.optDbl(11),
            userTranscript: r.str(12), analysisJSON: rawAnalysis.trimmed.isEmpty ? "{}" : rawAnalysis,
            modelAnswerText: r.str(14), modelAnswerAudioLocalPath: r.str(15), modelAnswerAudioDurationSec: r.optDbl(16)
        )
    }

    public func fetchRawCaptures() throws -> [RawCapture] {
        try performRead { conn in
            let sql = """
                SELECT id, source_url, page_title, skill_hint, payload_json, status, created_at
                FROM raw_captures ORDER BY created_at DESC, id DESC;
                """
            return try conn.queryRows(sql) { r in
                RawCapture(
                    id: r.i64(0), sourceUrl: r.str(1), pageTitle: r.str(2), skillHint: r.str(3),
                    payloadJson: r.str(4), status: RawCaptureStatus(rawValue: r.str(5)) ?? .pending,
                    createdAt: r.str(6)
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
        Int(try conn.queryInt64("SELECT COUNT(*) FROM raw_captures WHERE status = 'pending';") ?? 0)
    }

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
        let (resetEpoch, fileStampUnchanged): (UInt64, Bool) = cacheLock.withLock {
            let unchanged: Bool
            if !isInMemoryDatabase, let expected = cachedFileStamp,
               let cur = probeExternalFileStampLocked(), cur == expected
            {
                unchanged = true
            } else {
                unchanged = false
            }
            return (studyClipDedupResetEpoch, unchanged)
        }
        if studyClipDedupCache != nil && resetEpoch == studyClipDedupBuiltResetEpoch && fileStampUnchanged {
            return true
        }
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
            try conn.forEachRow(Self.studyClipDedupBuildSQL) { r in
                count += 1
                if count > Self.maxStudyClipDedupEntries { throw DedupCapHit.exceeded }
                recordStudyClipDedupEntryUnlocked(id: r.i64(0), selected: r.str(1), context: r.str(2))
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
        let normSelected = Self.sqliteLowerTrim(cleanSelected)
        let normContext = Self.sqliteLowerTrim(cleanContext)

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
                    existingId = try conn.queryInt64(sql, normSelected, normContext)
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
                let clip = try execReturningStudyClip(
                    insertSQL, notFoundId: nil, on: conn,
                    cleanSelected, cleanContext, resolved.highlightStart, resolved.highlightEnd,
                    cleanNote, cleanMeaning, (priority ?? .unrated).rawValue, skill.rawValue, sourceTest.trimmed, sourceURL.trimmed
                )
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
        priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder, on conn: SQLiteConnection
    ) throws -> ClipListResult {
        if extraClauses.isEmpty {
            return try fetchStudyClipsFusedUnlocked(
                clauses: baseClauses, params: baseParams, priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn
            )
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
        return ClipListResult(clips: clips, totalCount: totalCount, skillSourceGroups: skillSourceGroups)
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
            let (clipClauses, clipParams) = Self.clipFilterClauses(for: filter)
            let loadClips: (SQLiteConnection) throws -> ClipListResult = { conn in
                try self.fetchStudyClipsCoreUnlocked(
                    baseClauses: Self.masteredClauses(for: mastered), baseParams: [],
                    extraClauses: clipClauses, extraParams: clipParams,
                    priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn
                )
            }
            let loaded = clipClauses.isEmpty ? try performRead(loadClips) : try performReadTx(loadClips)
            if canCache { commitCache(domains: .studyClips, readEpochs: readEpochs) { storeResult(&$0, loaded) } }
            return loaded
        }
    }

    public func countClipsForConsolidation(filter: ClipNavigationFilter = .all) throws -> Int {
        try cachedRead(
            domains: .studyClips, lookup: { $0.clipCounts[filter] },
            store: { ReadCache.insertBounded($1, forKey: filter, into: &$0.clipCounts) },
            load: { conn in
                let (clauses, params) = Self.clipFilterClauses(for: filter)
                let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                return try conn.queryOne("SELECT COUNT(*) FROM study_clips \(whereSQL);", params) { $0.i(0) } ?? 0
            }
        )
    }

    private static func clipFilterClauses(for filter: ClipNavigationFilter) -> (clauses: [String], params: [String]) {
        switch filter {
        case .all: return ([], [])
        case .skill(let skill): return (["skill = ?"], [skill.rawValue])
        case .source(let skill, let sourceTest):
            let trimmed = sourceTest.trimmed
            return trimmed.isEmpty
                ? (["skill = ?", "TRIM(source_test) = ''"], [skill.rawValue])
                : (["skill = ?", "TRIM(source_test) = ?"], [skill.rawValue, trimmed])
        case .unclassified(let skill): return (["skill = ?", "TRIM(source_test) = ''"], [skill.rawValue])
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
                let (clauses, params) = Self.clipFilterClauses(for: filter)
                return try fetchStudyClipsFusedUnlocked(
                    clauses: clauses, params: params, computeSkillSourceGroups: false, on: conn
                ).clips
            }
        )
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
        try conn.forEachRow(sql, baseParams) { r in
            let count = r.i(2)
            totalCount += count
            guard let skill = r.skill(0) else { return }
            let source = r.str(1)
            rawBuckets.append(ClipSourceBucket(
                skill: skill, sourceTest: source, displayName: StudyClipSourceOrganizer.formatDisplayName(for: source),
                count: count, isUnclassified: source.isEmpty, latestCreatedAt: r.str(3)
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
            let rc = Self.stepWithRetry(listStmt)
            if rc == SQLITE_ROW {
                rawRowCount += 1
                guard let skill = r.skill(7) else {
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
                throw DatabaseError.executionFailed(sql: sql, message: conn.lastErrorMessage(), extendedCode: conn.lastExtendedErrorCode())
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
        return ClipListResult(clips: mergedClips, totalCount: totalRawRows, skillSourceGroups: skillSourceGroups)
    }

    private func fetchAllStudyClipsParallelIfEligible(
        priorityFilter: ClipPriorityFilter = .all, sortOrder: ClipSortOrder = .recentFirst,
        readEpochs: DomainEpochs, store: (inout ReadCache, ClipListResult) -> Void
    ) throws -> ClipListResult? {
        let targetPriorityRaw = priorityFilter.priorityValue?.rawValue
        let sortByPriority = (sortOrder == .priorityFirst && targetPriorityRaw == nil)
        return try performRead { conn0 -> ClipListResult? in
            let bounds: (minId: Int64, maxId: Int64)? = try conn0.queryOne(Self.studyClipsMinMaxIdSQL) { r in
                guard let lo = r.optI64(0), let hi = r.optI64(1) else { return nil }
                return (lo, hi)
            } ?? nil
            guard let bounds, bounds.maxId >= bounds.minId else {
                let empty = ClipListResult(clips: [], totalCount: 0, skillSourceGroups: [])
                _ = commitCache(domains: .studyClips, readEpochs: readEpochs) { cache in
                    lastAllStudyClipCountHint = 256
                    store(&cache, empty)
                }
                return empty
            }
            let span = UInt64(bitPattern: bounds.maxId &- bounds.minId)
            let extraSlots = span >= 350 ? acquireExtraReadSlots(maxExtra: 3) : []
            if extraSlots.isEmpty {
                let single = try fetchStudyClipsFusedUnlocked(
                    clauses: [], params: [], priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn0
                )
                _ = commitCache(domains: .studyClips, readEpochs: readEpochs) { cache in
                    lastAllStudyClipCountHint = max(256, single.totalCount)
                    store(&cache, single)
                }
                return single
            }

            let workers = extraSlots.count + 1
            let perSliceHint = max(256, Int(min(span, 65_536)) / workers + 32)

            @Sendable
            func scanRange(_ conn: SQLiteConnection, lo: Int64?, hi: Int64?) throws -> StudyClipsSliceScanResult {
                let sql = (lo != nil && hi != nil) ? Self.studyClipsIdBetweenSQL
                    : (lo != nil ? Self.studyClipsIdAboveSQL : Self.studyClipsIdAtMostSQL)
                return try conn.withStatement(sql) { stmt in
                    bindParams(stmt, optBind(lo), optBind(hi))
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
            guard let slices = try runParallelReadSlices(
                extraSlots: extraSlots,
                local: { try scanRange(conn0, lo: cuts.last, hi: nil) },
                remote: { idx, conn in
                    let hi = cuts[cuts.count - 1 - idx]
                    let lo: Int64? = (idx + 1 < cuts.count) ? cuts[cuts.count - 2 - idx] : nil
                    return try scanRange(conn, lo: lo, hi: hi)
                }
            ) else { return nil }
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
            bindParams(listStmt, params)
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
            return try execReturningStudyClip(sql, notFoundId: id, on: conn, id)
        }
    }

    public func resetStudyClipProgress(id: Int64) throws -> StudyClip { try toggleStudyClipMastered(id: id, isMastered: false) }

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
                let clamped = min(StudyClipConsolidationEngine.masteryTargetStreak, max(0, t.recallStreak))
                let sql = """
                UPDATE study_clips SET recall_streak = ?, last_recalled_at = ?, is_mastered = ?, mastered_at = ?,
                    updated_at = datetime('now', 'localtime') WHERE id = ? \(Self.studyClipReturningClause);
                """
                let updated = try execReturningStudyClip(
                    sql, notFoundId: id, on: conn, clamped, t.lastRecalledAt, t.isMastered, t.masteredAt, id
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
        try execReturningStudyClip(Self.updateStudyClipFieldsSQL, notFoundId: id, on: conn, note, meaning, priority?.rawValue, id)
    }

    @discardableResult
    public func deleteStudyClip(id: Int64) throws -> Bool {
        try performConditionalWrite(invalidating: .studyClips) { conn in
            try conn.exec("DELETE FROM study_clips WHERE id = ?;", id)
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

    @discardableResult
    public func deleteStudyClip(
        selectedText: String,
        contextSentence: String = "",
        highlightStart: Int = 0,
        highlightEnd: Int = 0,
        scope: StudyClipMatchScope = .exactContext
    ) throws -> [Int64] {
        let rawSelected = selectedText.trimmed
        guard !rawSelected.isEmpty else { return [] }
        let cleanContext = contextSentence.trimmed
        var normSelectedCandidates: [String] = [Self.sqliteLowerTrim(rawSelected)]
        if !cleanContext.isEmpty {
            let resolved = StudyClip.resolveDisplaySelection(
                selectedText: rawSelected, contextSentence: cleanContext, start: highlightStart, end: highlightEnd
            )
            let resolvedNorm = Self.sqliteLowerTrim(resolved.selectedText)
            if !resolvedNorm.isEmpty && !normSelectedCandidates.contains(resolvedNorm) {
                normSelectedCandidates.append(resolvedNorm)
            }
        }
        let normContext = Self.sqliteLowerTrim(cleanContext)

        return try performConditionalWrite(invalidating: .studyClips) { conn in
            let deletedIds: [Int64] = try inTransaction(on: conn) {
                var matchedIds = Set<Int64>()
                if !normContext.isEmpty {
                    let exactSQL = """
                    SELECT id FROM study_clips WHERE LOWER(TRIM(selected_text)) = ? AND LOWER(TRIM(context_sentence)) = ?;
                    """
                    for candidate in normSelectedCandidates {
                        try conn.forEachRow(exactSQL, candidate, normContext) { matchedIds.insert($0.i64(0)) }
                    }
                }
                switch scope {
                case .exactContext:
                    break
                case .source(let skill, let sourceTest):
                    let trimmedSource = sourceTest.trimmed
                    if !trimmedSource.isEmpty {
                        let sourceSQL = """
                        SELECT id FROM study_clips WHERE skill = ? AND TRIM(source_test) = ? AND LOWER(TRIM(selected_text)) = ?;
                        """
                        for candidate in normSelectedCandidates {
                            try conn.forEachRow(sourceSQL, skill.rawValue, trimmedSource, candidate) {
                                matchedIds.insert($0.i64(0))
                            }
                        }
                    }
                case .writingSubmission(let submission):
                    let matcher = ReviewRecordHierarchy.WritingSubmissionClipMatcher(submission: submission)
                    let writingSQL = """
                    SELECT id, source_test FROM study_clips WHERE skill = 'writing' AND source_test != '' AND LOWER(TRIM(selected_text)) = ?;
                    """
                    for candidate in normSelectedCandidates {
                        try conn.forEachRow(writingSQL, candidate) { r in
                            if matcher.matches(clipSourceTest: r.str(1)) { matchedIds.insert(r.i64(0)) }
                        }
                    }
                }
                guard !matchedIds.isEmpty else { return [] }
                let orderedIds = matchedIds.sorted()
                var removed: [Int64] = []
                removed.reserveCapacity(orderedIds.count)
                for id in orderedIds {
                    try conn.exec("DELETE FROM study_clips WHERE id = ?;", id)
                    if sqlite3_changes(conn.handle) > 0 { removed.append(id) }
                }
                return removed
            }
            if !deletedIds.isEmpty && studyClipDedupCache != nil {
                if !studyClipDedupHasDuplicates {
                    for id in deletedIds {
                        if let removedKey = studyClipDedupById.removeValue(forKey: id) {
                            studyClipDedupCache?.removeValue(forKey: removedKey)
                        } else {
                            invalidateStudyClipDedupCacheUnlocked()
                            break
                        }
                    }
                } else {
                    invalidateStudyClipDedupCacheUnlocked()
                }
            }
            return (deletedIds, !deletedIds.isEmpty)
        }
    }

    private func execReturningStudyClip<each P: SQLiteBindable>(
        _ sql: String, notFoundId: Int64?, on conn: SQLiteConnection, _ params: repeat each P
    ) throws -> StudyClip {
        if let clip = try conn.queryOne(sql, repeat each params, map: readStudyClipRow) { return clip }
        if let notFoundId { throw DatabaseError.invalidData("Study clip \(notFoundId) not found.") }
        throw DatabaseError.executionFailed(sql: sql, message: conn.lastErrorMessage(), extendedCode: conn.lastExtendedErrorCode())
    }

    private func fetchOptionalStudyClipByIdUnlocked(_ id: Int64, on conn: SQLiteConnection) throws -> StudyClip? {
        try conn.queryOne("SELECT \(Self.studyClipColumnsSQL) FROM study_clips WHERE id = ?;", id, map: readStudyClipRow)
    }

    private func readStudyClipRow(_ r: SQLiteRow) throws -> StudyClip {
        guard let skill = r.skill(7) else {
            throw DatabaseError.invalidData("Unknown skill '\(r.str(7))' in study_clips")
        }
        let createdAt = r.str(14)
        return StudyClip(
            id: r.i64(0), selectedText: r.str(1), contextSentence: r.str(2),
            highlightStart: r.i(3), highlightEnd: r.i(4), note: r.str(5), meaning: r.str(6),
            priority: StudyClipPriority(rawValue: r.i(16)) ?? .unrated, skill: skill,
            sourceTest: r.str(8), sourceURL: r.str(9), isMastered: r.bool(10), masteredAt: r.optStr(11),
            recallStreak: r.i(12), lastRecalledAt: r.optStr(13), createdAt: createdAt,
            updatedAt: Self.columnsHaveEqualBytes(r.stmt, lhs: 14, rhs: 15) ? createdAt : r.str(15)
        )
    }

    public func captureFingerprintExists(_ fingerprint: String) throws -> Bool {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return false }
        let anyKey = CaptureRichnessCacheKey(fingerprint: trimmed, scope: "any")
        let state = inspectCache(domains: CacheDomain.captureRichnessReadDomains) { cache, _ in
            cache.persistedCaptureRichness[anyKey]
        }
        if let entry = state.value ?? nil, entry.value != nil {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return true
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
        let norm = CaptureCanonicalIdentity.normalizeLookupFingerprint(trimmed)
        let sql = """
        SELECT EXISTS(
            SELECT 1 FROM practice_logs WHERE capture_fingerprint IN (?1, ?2)
                OR REPLACE(REPLACE(LOWER(capture_fingerprint), '.html.json', ''), '.html', '') = ?2
            UNION ALL SELECT 1 FROM writing_submissions WHERE capture_fingerprint IN (?1, ?2)
                OR REPLACE(REPLACE(LOWER(capture_fingerprint), '.html.json', ''), '.html', '') = ?2
            UNION ALL SELECT 1 FROM speaking_sessions WHERE capture_fingerprint IN (?1, ?2)
                OR REPLACE(REPLACE(LOWER(capture_fingerprint), '.html.json', ''), '.html', '') = ?2
        );
        """
        return try performRead { conn in try conn.queryOne(sql, trimmed, norm) { $0.bool(0) } ?? false }
    }

    private struct RichnessGroupMediaLite: Decodable {
        let questionType: String
        let imageUrls: [String]
        let imageLocalPaths: [String]

        private enum CodingKeys: String, CodingKey {
            case questionType = "question_type"
            case imageUrls = "image_urls"
            case imageLocalPaths = "image_local_paths"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            questionType = c.decStr(.questionType)
            imageUrls = c.decLossy(String.self, .imageUrls)
            imageLocalPaths = c.decLossy(String.self, .imageLocalPaths)
        }
    }

    private func isLocalAttachmentPresent(_ path: String) -> Bool {
        DataDomainUtil.isLocalCachedPath(path, in: attachmentStore)
    }

    private static func captureRichnessCacheScope(for draft: CaptureDraft?, fingerprint: String) -> String {
        switch draft {
        case .objectiveTest(let o)?:
            let r = CanonicalTestIdentity.resolveObjective(
                testName: o.testName, skill: o.skill, totalQuestions: o.resolvedTotalQuestions,
                coveredParts: Set(o.items.map(\.part).filter { $0 > 0 }), bandScore: o.bandScore, isMockHint: o.isMock,
                sourceEntityId: o.sourceEntityId, sourceUrl: o.sourceUrl, captureFingerprint: o.captureFingerprint
            )
            return "obj:\(o.skill.rawValue):\(r.canonicalUnitKey)"
        case .writing(let w)?:
            let r = CanonicalTestIdentity.resolveWriting(
                testName: w.testName, taskType: w.taskType, isMockHint: w.isMock,
                sourceEntityId: w.sourceEntityId, sourceUrl: w.sourceUrl, captureFingerprint: w.captureFingerprint
            )
            return "wrt:\(w.taskType.rawValue):\(r.canonicalUnitKey)"
        case .speaking(let s)?:
            let r = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: s.topicTitle, partScope: s.partScope,
                coveredParts: Set(s.questions.map(\.part).filter { (1...3).contains($0) }), isMockHint: s.isMock,
                sourceEntityId: s.sourceEntityId, sourceUrl: s.sourceUrl, captureFingerprint: s.captureFingerprint
            )
            return "spk:\(r.canonicalUnitKey)"
        case .snapshot?:
            return "snap"
        case nil:
            return "any"
        }
    }

    public func fetchPersistedCaptureRichness(
        forFingerprint fingerprint: String, fallbackDraft draft: CaptureDraft? = nil
    ) throws -> PersistedCaptureRichness? {
        if let trimmed = DataDomainUtil.nonEmpty(fingerprint) {
            let scope = Self.captureRichnessCacheScope(for: draft, fingerprint: trimmed)
            let cacheKey = CaptureRichnessCacheKey(fingerprint: trimmed, scope: scope)
            let domains = CacheDomain.captureRichnessReadDomains
            let storeEpoch = AttachmentStore.currentMutationEpoch
            let state = inspectCache(domains: domains) { cache, dbEpoch -> CachedCaptureRichnessEntry? in
                guard let c = cache.persistedCaptureRichness[cacheKey], c.dbAttachmentEpoch == dbEpoch, c.storeMutationEpoch == storeEpoch
                else { return nil }
                return c
            }
            if let cached = state.value ?? nil {
                ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
                if let val = cached.value { return val }
            } else {
                ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
                let loaded: PersistedCaptureRichness? = try performReadTx { conn in
                    switch draft {
                    case .writing(let w)?:
                        let wr = CanonicalTestIdentity.resolveWriting(
                            testName: w.testName, taskType: w.taskType, isMockHint: w.isMock,
                            sourceEntityId: w.sourceEntityId, sourceUrl: w.sourceUrl, captureFingerprint: trimmed
                        )
                        if let hit = try findByExactOrNormalizedFingerprintUnlocked(
                            table: "writing_submissions", fingerprint: trimmed,
                            scopeColumn: "task_type", scopeValue: w.taskType.rawValue,
                            preferredUnitKey: wr.canonicalUnitKey, on: conn
                        ) {
                            return try fetchWritingPersistedRichnessUnlocked(
                                submissionId: hit.id,
                                matchKind: hit.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                on: conn
                            )
                        }
                        return nil
                    case .speaking?:
                        if let hit = try findByExactOrNormalizedFingerprintUnlocked(
                            table: "speaking_sessions", fingerprint: trimmed, on: conn
                        ) {
                            return try fetchSpeakingPersistedRichnessUnlocked(
                                sessionId: hit.id,
                                matchKind: hit.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                matchedFingerprint: DataDomainUtil.nonEmpty(hit.fingerprint), on: conn
                            )
                        }
                        return nil
                    case .objectiveTest(let o)?:
                        if let hit = try findByExactOrNormalizedFingerprintUnlocked(
                            table: "practice_logs", fingerprint: trimmed,
                            scopeColumn: "skill", scopeValue: o.skill.rawValue, on: conn
                        ) {
                            return try fetchObjectivePersistedRichnessUnlocked(
                                logId: hit.id, skill: o.skill,
                                matchKind: hit.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                matchedFingerprint: DataDomainUtil.nonEmpty(hit.fingerprint), on: conn
                            )
                        }
                        return nil
                    case .snapshot?:
                        return nil
                    case nil:
                        if let w = try findByExactOrNormalizedFingerprintUnlocked(
                            table: "writing_submissions", fingerprint: trimmed, on: conn
                        ) {
                            return try fetchWritingPersistedRichnessUnlocked(
                                submissionId: w.id,
                                matchKind: w.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                on: conn
                            )
                        }
                        if let s = try findByExactOrNormalizedFingerprintUnlocked(
                            table: "speaking_sessions", fingerprint: trimmed, on: conn
                        ) {
                            return try fetchSpeakingPersistedRichnessUnlocked(
                                sessionId: s.id,
                                matchKind: s.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                matchedFingerprint: DataDomainUtil.nonEmpty(s.fingerprint), on: conn
                            )
                        }
                        if let log = try findPracticeLogByExactOrNormalizedFingerprintUnlocked(fingerprint: trimmed, on: conn) {
                            return try fetchObjectivePersistedRichnessUnlocked(
                                logId: log.id, skill: log.skill,
                                matchKind: log.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                                matchedFingerprint: DataDomainUtil.nonEmpty(log.fingerprint), on: conn
                            )
                        }
                        return nil
                    }
                }
                if state.canCache, AttachmentStore.currentMutationEpoch == storeEpoch {
                    commitCache(domains: domains, readEpochs: state.epochs, extraGuard: { attachmentWriteEpoch == state.dbAttachEpoch }) {
                        ReadCache.insertBounded(
                            (loaded, state.dbAttachEpoch, storeEpoch), forKey: cacheKey, into: &$0.persistedCaptureRichness
                        )
                    }
                }
                if let loaded { return loaded }
            }
        }
        switch draft {
        case .objectiveTest(let objective)?:
            return try performReadTx { conn in
                guard let match = try findExistingObjectiveLogUnlocked(
                    for: objective, skipExactFingerprint: true, on: conn
                ) else { return nil }
                return try fetchObjectivePersistedRichnessUnlocked(
                    logId: match.logId, skill: objective.skill,
                    matchKind: match.attemptStatus == .archived ? .archivedAttempt : match.matchKind,
                    matchedFingerprint: DataDomainUtil.nonEmpty(match.fingerprint), on: conn
                )
            }
        case .writing(let writing)?:
            return try performReadTx { conn in
                if let alias = try findAuthoritativeWritingAliasUnlocked(for: writing, on: conn) {
                    return try fetchWritingPersistedRichnessUnlocked(
                        submissionId: alias.id,
                        matchKind: alias.attemptStatus == .archived ? .archivedAttempt : .authoritativeAlias,
                        on: conn
                    )
                }
                let wr = CanonicalTestIdentity.resolveWriting(
                    testName: writing.testName, taskType: writing.taskType, isMockHint: writing.isMock,
                    sourceEntityId: writing.sourceEntityId, sourceUrl: writing.sourceUrl,
                    captureFingerprint: writing.captureFingerprint
                )
                if let canonId = try findActiveCanonicalWritingSubmissionIdUnlocked(
                    taskType: writing.taskType, resolved: wr, on: conn
                ) {
                    return try fetchWritingPersistedRichnessUnlocked(
                        submissionId: canonId, matchKind: .canonicalKey, on: conn
                    )
                }
                guard let id = try findDuplicateWritingSubmissionIdUnlocked(for: writing, on: conn) else { return nil }
                return try fetchWritingPersistedRichnessUnlocked(
                    submissionId: id, matchKind: .writingContentFallback, on: conn
                )
            }
        case .speaking(let speaking)?:
            return try performReadTx { conn in
                if let alias = try findAuthoritativeSpeakingAliasUnlocked(for: speaking, on: conn) {
                    return try fetchSpeakingPersistedRichnessUnlocked(
                        sessionId: alias.id,
                        matchKind: alias.attemptStatus == .archived ? .archivedAttempt : .authoritativeAlias,
                        matchedFingerprint: DataDomainUtil.nonEmpty(alias.fingerprint), on: conn
                    )
                }
                let sr = CanonicalTestIdentity.resolveSpeaking(
                    topicTitle: speaking.topicTitle, partScope: speaking.partScope,
                    coveredParts: Set(speaking.questions.map(\.part).filter { (1...3).contains($0) }),
                    isMockHint: speaking.isMock, sourceEntityId: speaking.sourceEntityId,
                    sourceUrl: speaking.sourceUrl, captureFingerprint: speaking.captureFingerprint
                )
                if let canon = try findActiveCanonicalSpeakingSessionUnlocked(resolved: sr, on: conn) {
                    return try fetchSpeakingPersistedRichnessUnlocked(
                        sessionId: canon.id, matchKind: .canonicalKey,
                        matchedFingerprint: DataDomainUtil.nonEmpty(canon.fingerprint), on: conn
                    )
                }
                guard let match = try findDuplicateSpeakingSessionMatchUnlocked(for: speaking, on: conn) else { return nil }
                return try fetchSpeakingPersistedRichnessUnlocked(
                    sessionId: match.sessionId,
                    matchKind: .speakingAudioFallback,
                    matchedFingerprint: DataDomainUtil.nonEmpty(match.fingerprint),
                    speakingFallbackNeedsCacheBackfill: match.singleSessionCovered && !match.allMatchedAudioCached,
                    on: conn
                )
            }
        default:
            return nil
        }
    }

    private func findByExactOrNormalizedFingerprintUnlocked(
        table: String, fingerprint: String,
        scopeColumn: String? = nil, scopeValue: String? = nil, preferredUnitKey: String? = nil,
        on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        let trimmed = fingerprint.trimmed
        guard !trimmed.isEmpty else { return nil }
        let scopePrefix = scopeColumn.map { "\($0) = ? AND " } ?? ""
        let orderClause: String
        if let preferredUnitKey, !preferredUnitKey.isEmpty {
            orderClause = "CASE WHEN canonical_unit_key = ? THEN 0 ELSE 1 END ASC, CASE WHEN attempt_status = 'active' THEN 0 ELSE 1 END ASC, id DESC"
        } else {
            orderClause = "CASE WHEN attempt_status = 'active' THEN 0 ELSE 1 END ASC, id DESC"
        }
        let unitBind: String? = (preferredUnitKey?.isEmpty == false) ? preferredUnitKey : nil

        let exactSQL = "SELECT id, capture_fingerprint, attempt_status FROM \(table) WHERE \(scopePrefix)capture_fingerprint = ? ORDER BY \(orderClause) LIMIT 1;"
        if let hit = try conn.queryOne(exactSQL, optBind(scopeValue), trimmed, optBind(unitBind), map: {
            (id: $0.i64(0), fingerprint: $0.str(1), attemptStatus: AttemptStatus(rawValue: $0.str(2)) ?? .active)
        }) { return hit }

        let norm = CaptureCanonicalIdentity.normalizeLookupFingerprint(trimmed)
        guard !norm.isEmpty else { return nil }
        if norm != trimmed,
           let hit = try conn.queryOne(exactSQL, optBind(scopeValue), norm, optBind(unitBind), map: {
               (id: $0.i64(0), fingerprint: $0.str(1), attemptStatus: AttemptStatus(rawValue: $0.str(2)) ?? .active)
           })
        {
            return hit
        }

        // D11: Support mid-string `.html` / `.html.json` normalization in SQLite scan
        let scanSQL = """
            SELECT id, capture_fingerprint, attempt_status FROM \(table)
            WHERE \(scopePrefix)capture_fingerprint != ''
              AND (INSTR(LOWER(capture_fingerprint), ?) > 0
                   OR REPLACE(REPLACE(LOWER(capture_fingerprint), '.html.json', ''), '.html', '') = ?)
            ORDER BY \(orderClause);
            """
        var found: (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)?
        try conn.forEachRow(scanSQL, optBind(scopeValue), norm, norm, optBind(unitBind)) { r in
            guard found == nil else { return }
            let rowFp = r.str(1)
            if CaptureCanonicalIdentity.normalizeLookupFingerprint(rowFp) == norm {
                found = (r.i64(0), rowFp, AttemptStatus(rawValue: r.str(2)) ?? .active)
            }
        }
        return found
    }

    private func findPracticeLogByExactOrNormalizedFingerprintUnlocked(
        fingerprint: String, skill: Skill? = nil, on conn: SQLiteConnection
    ) throws -> (id: Int64, skill: Skill?, fingerprint: String, attemptStatus: AttemptStatus)? {
        guard let hit = try findByExactOrNormalizedFingerprintUnlocked(
            table: "practice_logs", fingerprint: fingerprint,
            scopeColumn: skill != nil ? "skill" : nil, scopeValue: skill?.rawValue, on: conn
        ) else { return nil }
        return try conn.queryOne(
            "SELECT id, skill, capture_fingerprint, attempt_status FROM practice_logs WHERE id = ? LIMIT 1;", hit.id
        ) { ($0.i64(0), $0.skill(1), $0.str(2), AttemptStatus(rawValue: $0.str(3)) ?? .active) }
    }

    private func promotedCaptureFingerprintUnlocked(
        table: String, rowId: Int64, existing: String, incoming: String, skill: Skill, on conn: SQLiteConnection
    ) throws -> String {
        let ex = existing.trimmed
        let inc = incoming.trimmed
        guard !inc.isEmpty, ex != inc else { return existing }
        let canPromote = ex.isEmpty
            || (!CaptureCanonicalIdentity.isAuthoritativeFingerprint(ex, skill: skill)
                && CaptureCanonicalIdentity.isAuthoritativeFingerprint(inc, skill: skill))
        guard canPromote else { return existing }
        let taken = try conn.queryInt64(
            "SELECT id FROM \(table) WHERE capture_fingerprint = ? AND id != ? LIMIT 1;", inc, rowId
        ) != nil
        return taken ? existing : inc
    }

    private func findAuthoritativeAliasUnlocked(
        table: String, scopeColumn: String?, scopeValue: String?, orderBy: String,
        skill: Skill, taskType: WritingTaskType? = nil, fingerprint: String, sourceUrl: String, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        guard let authId = CaptureCanonicalIdentity.authoritativeId(fingerprint: fingerprint, sourceUrl: sourceUrl, skill: skill),
              let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                  fingerprint: fingerprint, sourceUrl: sourceUrl, skill: skill, taskType: taskType
              )
        else { return nil }
        let matchExpr = "(INSTR(LOWER(capture_fingerprint), ?) > 0 OR INSTR(LOWER(source_url), ?) > 0)"
        let whereSQL = scopeColumn.map { "\($0) = ? AND \(matchExpr)" } ?? matchExpr
        let sql = """
            SELECT id, capture_fingerprint, source_url, attempt_status FROM \(table)
            WHERE \(whereSQL)
            ORDER BY CASE WHEN attempt_status = 'active' THEN 0 ELSE 1 END ASC, \(orderBy);
            """
        var found: (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)?
        let handleRow: (SQLiteRow) -> Void = { r in
            guard found == nil else { return }
            let rowFp = r.str(1)
            if CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: rowFp, sourceUrl: r.str(2), skill: skill, taskType: taskType
            ) == authKey {
                found = (r.i64(0), rowFp, AttemptStatus(rawValue: r.str(3)) ?? .active)
            }
        }
        if let scopeValue { try conn.forEachRow(sql, scopeValue, authId, authId) { handleRow($0) } }
        else { try conn.forEachRow(sql, authId, authId) { handleRow($0) } }
        return found
    }

    private func findAuthoritativeObjectiveAliasUnlocked(
        skill: Skill, fingerprint: String, sourceUrl: String, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        try findAuthoritativeAliasUnlocked(
            table: "practice_logs", scopeColumn: "skill", scopeValue: skill.rawValue,
            orderBy: "(SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = practice_logs.id) DESC, id ASC",
            skill: skill, fingerprint: fingerprint, sourceUrl: sourceUrl, on: conn
        )
    }

    private func findAuthoritativeWritingAliasUnlocked(
        for draft: CapturedWritingDraft, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        try findAuthoritativeAliasUnlocked(
            table: "writing_submissions", scopeColumn: "task_type", scopeValue: draft.taskType.rawValue,
            orderBy: "CASE WHEN status = 'graded' THEN 0 ELSE 1 END ASC, id ASC",
            skill: .writing, taskType: draft.taskType, fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, on: conn
        )
    }

    private func findAuthoritativeSpeakingAliasUnlocked(
        for draft: CapturedSpeakingDraft, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        try findAuthoritativeAliasUnlocked(
            table: "speaking_sessions", scopeColumn: nil, scopeValue: nil,
            orderBy: "CASE WHEN status = 'graded' THEN 0 ELSE 1 END ASC, id ASC",
            skill: .speaking, fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, on: conn
        )
    }

    private static func hasConflictingAuthoritativeKey(
        incomingKey: String?, rowFingerprint: String, rowUrl: String, skill: Skill, taskType: WritingTaskType? = nil
    ) -> Bool {
        guard let incomingKey,
              let rowKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                  fingerprint: rowFingerprint, sourceUrl: rowUrl, skill: skill, taskType: taskType
              )
        else { return false }
        return incomingKey != rowKey
    }

    private struct ObjectiveLogMatch {
        let logId: Int64
        let matchKind: PersistedCaptureMatchKind
        let fingerprint: String
        let attemptStatus: AttemptStatus
    }

    private func findActiveCanonicalObjectiveLogUnlocked(
        skill: Skill, resolved: CanonicalTestIdentityResult, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String)? {
        if !resolved.canonicalTestKey.isEmpty {
            let sql = """
            SELECT id, capture_fingerprint FROM practice_logs
            WHERE attempt_status = 'active' AND skill = ? AND canonical_test_key = ? AND canonical_unit_key = ?
            ORDER BY id DESC LIMIT 1;
            """
            if let hit = try conn.queryOne(sql, skill.rawValue, resolved.canonicalTestKey, resolved.canonicalUnitKey, map: {
                (id: $0.i64(0), fingerprint: $0.str(1))
            }) { return hit }
        }
        if !resolved.sourceEntityId.isEmpty {
            let entSQL = """
            SELECT id, capture_fingerprint, canonical_unit_key FROM practice_logs
            WHERE attempt_status = 'active' AND skill = ? AND source_entity_id = ?
            ORDER BY id DESC;
            """
            var hit: (id: Int64, fingerprint: String)?
            try conn.forEachRow(entSQL, skill.rawValue, resolved.sourceEntityId) { r in
                guard hit == nil else { return }
                let rowUnit = r.str(2)
                if resolved.canonicalUnitKey.isEmpty || rowUnit.isEmpty || rowUnit == resolved.canonicalUnitKey {
                    hit = (r.i64(0), r.str(1))
                }
            }
            if let hit { return hit }
        }
        return nil
    }

    private func findActiveCanonicalWritingSubmissionIdUnlocked(
        taskType: WritingTaskType, resolved: CanonicalTestIdentityResult, on conn: SQLiteConnection
    ) throws -> Int64? {
        if !resolved.canonicalTestKey.isEmpty {
            let sql = """
            SELECT id FROM writing_submissions
            WHERE attempt_status = 'active' AND task_type = ? AND canonical_test_key = ? AND canonical_unit_key = ?
            ORDER BY id DESC LIMIT 1;
            """
            if let hit = try conn.queryInt64(sql, taskType.rawValue, resolved.canonicalTestKey, resolved.canonicalUnitKey) {
                return hit
            }
        }
        if !resolved.sourceEntityId.isEmpty {
            let sql = """
            SELECT id, canonical_unit_key FROM writing_submissions
            WHERE attempt_status = 'active' AND task_type = ? AND source_entity_id = ?
            ORDER BY id DESC;
            """
            var hit: Int64?
            try conn.forEachRow(sql, taskType.rawValue, resolved.sourceEntityId) { r in
                guard hit == nil else { return }
                let rowIsMock = r.str(1).hasPrefix("mock:")
                if rowIsMock == resolved.isMock { hit = r.i64(0) }
            }
            if let hit { return hit }
        }
        return nil
    }

    private func findActiveCanonicalSpeakingSessionUnlocked(
        resolved: CanonicalTestIdentityResult, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String)? {
        if !resolved.canonicalTestKey.isEmpty && !resolved.canonicalUnitKey.isEmpty {
            let sql = """
            SELECT id, capture_fingerprint FROM speaking_sessions
            WHERE attempt_status = 'active' AND canonical_test_key = ? AND canonical_unit_key = ?
            ORDER BY id DESC LIMIT 1;
            """
            if let hit = try conn.queryOne(sql, resolved.canonicalTestKey, resolved.canonicalUnitKey, map: {
                (id: $0.i64(0), fingerprint: $0.str(1))
            }) { return hit }
        }
        if !resolved.sourceEntityId.isEmpty {
            // Stable Koolearn speaking entity ID merges cross-day turns and part2 -> part2_3 upgrades!
            let entSQL = """
            SELECT id, capture_fingerprint FROM speaking_sessions
            WHERE attempt_status = 'active' AND source_entity_id = ?
            ORDER BY CASE WHEN status = 'graded' THEN 0 ELSE 1 END ASC, id DESC LIMIT 1;
            """
            if let hit = try conn.queryOne(entSQL, resolved.sourceEntityId, map: {
                (id: $0.i64(0), fingerprint: $0.str(1))
            }) { return hit }
        }
        return nil
    }

    private func findExistingObjectiveLogUnlocked(
        for draft: CapturedObjectiveTestDraft, skipExactFingerprint: Bool, on conn: SQLiteConnection
    ) throws -> ObjectiveLogMatch? {
        // Step 1: Exact/normalized fingerprint across active + archived (scoped by skill!)
        if !skipExactFingerprint,
           let exact = try findByExactOrNormalizedFingerprintUnlocked(
               table: "practice_logs", fingerprint: draft.captureFingerprint,
               scopeColumn: "skill", scopeValue: draft.skill.rawValue, on: conn
           )
        {
            return ObjectiveLogMatch(
                logId: exact.id, matchKind: exact.attemptStatus == .archived ? .archivedAttempt : .exactFingerprint,
                fingerprint: exact.fingerprint, attemptStatus: exact.attemptStatus
            )
        }
        // Step 2: Authoritative alias across active + archived (NEW-4)
        if let alias = try findAuthoritativeObjectiveAliasUnlocked(
            skill: draft.skill, fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, on: conn
        ) {
            return ObjectiveLogMatch(
                logId: alias.id, matchKind: alias.attemptStatus == .archived ? .archivedAttempt : .authoritativeAlias,
                fingerprint: alias.fingerprint, attemptStatus: alias.attemptStatus
            )
        }
        // Step 3a: Active canonical slot / entity match
        let resolved = CanonicalTestIdentity.resolveObjective(
            testName: draft.testName, skill: draft.skill, totalQuestions: draft.resolvedTotalQuestions,
            coveredParts: Set(draft.items.map(\.part).filter { $0 > 0 }), bandScore: draft.bandScore, isMockHint: draft.isMock,
            sourceEntityId: draft.sourceEntityId, sourceUrl: draft.sourceUrl, captureFingerprint: draft.captureFingerprint
        )
        if let canon = try findActiveCanonicalObjectiveLogUnlocked(skill: draft.skill, resolved: resolved, on: conn) {
            return ObjectiveLogMatch(logId: canon.id, matchKind: .canonicalKey, fingerprint: canon.fingerprint, attemptStatus: .active)
        }
        // Step 3b: Content fallback across active rows WITHOUT practiced_date = today lock (D8!)
        guard !draft.items.isEmpty else { return nil }
        let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: draft.skill
        )
        let candSQL = """
        SELECT pl.id, pl.test_name, pl.capture_fingerprint, pl.source_url FROM practice_logs pl
        WHERE pl.attempt_status = 'active' AND pl.skill = ?
        ORDER BY (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id) DESC, pl.id DESC;
        """
        var candidates: [(id: Int64, testName: String, fingerprint: String)] = []
        try conn.forEachRow(candSQL, draft.skill.rawValue) { r in
            let rowFp = r.str(2)
            if !Self.hasConflictingAuthoritativeKey(incomingKey: inAuthKey, rowFingerprint: rowFp, rowUrl: r.str(3), skill: draft.skill) {
                candidates.append((r.i64(0), r.str(1), rowFp))
            }
        }
        guard !candidates.isEmpty else { return nil }

        var incomingMap: [Int: (user: String, correct: String)] = [:]
        incomingMap.reserveCapacity(draft.items.count)
        for item in draft.items where item.qNum > 0 {
            incomingMap[item.qNum] = (
                CaptureCanonicalIdentity.normalizeAnswerToken(item.userAnswer),
                CaptureCanonicalIdentity.normalizeAnswerToken(item.correctAnswer)
            )
        }
        guard !incomingMap.isEmpty else { return nil }
        let incomingDigest = CaptureCanonicalIdentity.objectiveContentDigest(skill: draft.skill, normalizedItemsByQNum: incomingMap)

        let placeholders = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        var candItemsByLog: [Int64: [Int: (user: String, correct: String)]] = [:]
        candItemsByLog.reserveCapacity(candidates.count)
        try conn.forEachRow(
            "SELECT log_id, q_num, user_answer, correct_answer FROM question_items WHERE log_id IN (\(placeholders));",
            candidates.map(\.id), cacheable: false
        ) { r in
            let qNum = r.i(1)
            guard qNum > 0 else { return }
            candItemsByLog[r.i64(0), default: [:]][qNum] = (
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(2)),
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(3))
            )
        }

        var bestPartial: ObjectiveLogMatch?
        for cand in candidates {
            guard let candMap = candItemsByLog[cand.id], !candMap.isEmpty else { continue }
            let smaller = incomingMap.count <= candMap.count ? incomingMap : candMap
            let larger = incomingMap.count <= candMap.count ? candMap : incomingMap
            var allOverlapMatch = true, nonEmptyUser = 0, nonEmptyCorrect = 0
            for (qNum, sVal) in smaller {
                guard let lVal = larger[qNum], lVal.user == sVal.user, lVal.correct == sVal.correct else { allOverlapMatch = false; break }
                if !sVal.user.isEmpty { nonEmptyUser += 1 }
                if !sVal.correct.isEmpty { nonEmptyCorrect += 1 }
            }
            guard allOverlapMatch, nonEmptyUser > 0 || (smaller.count >= 4 && nonEmptyCorrect * 2 >= smaller.count),
                  CaptureCanonicalIdentity.areObjectiveTitlesCompatible(
                      incoming: draft.testName, existing: cand.testName,
                      overlapCount: smaller.count, hasNonEmptyUserAnswer: nonEmptyUser > 0,
                      isGenericName: Self.isGenericTestName, skill: draft.skill
                  )
            else { continue }
            let match = ObjectiveLogMatch(logId: cand.id, matchKind: .objectiveContentFallback, fingerprint: cand.fingerprint, attemptStatus: .active)
            if incomingMap.count == candMap.count
                && CaptureCanonicalIdentity.objectiveContentDigest(skill: draft.skill, normalizedItemsByQNum: candMap) == incomingDigest
            { return match }
            if bestPartial == nil { bestPartial = match }
        }
        return bestPartial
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
        logId: Int64, skill: Skill?, matchKind: PersistedCaptureMatchKind = .exactFingerprint,
        matchedFingerprint: String? = nil, on conn: SQLiteConnection
    ) throws -> PersistedCaptureRichness {
        let meta = try conn.queryOne(
            """
            SELECT pl.attempt_status, pl.canonical_test_key, pl.canonical_unit_key,
                   CASE WHEN EXISTS(SELECT 1 FROM question_items qi WHERE qi.log_id = pl.id
                                    AND (TRIM(qi.agy_error_type) != '' OR TRIM(qi.agy_diagnosis) != ''
                                         OR TRIM(qi.evidence_anchor_json) NOT IN ('', '{}')))
                             OR EXISTS(SELECT 1 FROM review_drills rd WHERE rd.log_id = pl.id)
                        THEN 1 ELSE 0 END
            FROM practice_logs pl WHERE pl.id = ? LIMIT 1;
            """, logId
        ) { (status: AttemptStatus(rawValue: $0.str(0)) ?? .active, testKey: $0.str(1), unitKey: $0.str(2), reviewed: $0.bool(3)) }
            ?? (status: .active, testKey: "", unitKey: "", reviewed: false)

        var acc = CaptureRichnessScore.ObjectiveAccumulator(skill: skill)
        var itemCount = 0
        var expectedParts = Set<Int>()
        try conn.forEachRow(Self.objectiveRichnessItemsByPartSQL, logId) { r in
            let part = r.i(0)
            let cnt = r.i(1)
            itemCount += cnt
            if cnt > 0 && acc.validRange.contains(part) { expectedParts.insert(part) }
        }
        try conn.forEachRow(Self.objectiveRichnessMaterialsSQL, logId) { r in
            acc.addMaterial(
                part: r.i(0), blocks: max(0, r.i(1)), groups: max(0, r.i(2)),
                audioUrl: r.str(3).trimmed, audioLocal: r.str(4).trimmed, isCached: isLocalAttachmentPresent
            )
            let mediaJSON = r.str(5).trimmed
            if !mediaJSON.isEmpty {
                for g in LenientJSON.decodeLossyArray(RichnessGroupMediaLite.self, from: mediaJSON) {
                    acc.addGroupImages(
                        urls: g.imageUrls, locals: g.imageLocalPaths,
                        requiresDiagram: DataDomainUtil.isVisualDiagramType(g.questionType), isCached: isLocalAttachmentPresent
                    )
                }
            }
        }
        let fin = acc.finalize(itemCount: itemCount, expectedParts: expectedParts)
        let isArchived = meta.status == .archived || matchKind == .archivedAttempt
        return PersistedCaptureRichness(
            score: fin.score, hasUncachedMedia: fin.hasUncached, hasIncompletePartMaterials: fin.incomplete,
            dedupMatchKind: isArchived ? .archivedAttempt : matchKind,
            matchedRecordId: logId, matchedFingerprint: matchedFingerprint,
            isArchivedMatch: isArchived, attemptStatus: isArchived ? .archived : .active,
            isGradedOrReviewed: meta.reviewed, canonicalTestKey: meta.testKey, canonicalUnitKey: meta.unitKey,
            coveredParts: expectedParts.union(acc.materialParts)
        )
    }

    private func fetchWritingPersistedRichnessUnlocked(
        submissionId: Int64, matchKind: PersistedCaptureMatchKind = .exactFingerprint, on conn: SQLiteConnection
    ) throws -> PersistedCaptureRichness? {
        let sql = """
            SELECT prompt_text, essay_text, word_count, image_paths_json, capture_fingerprint,
                   attempt_status, status, band_overall, review_json, canonical_test_key, canonical_unit_key
            FROM writing_submissions WHERE id = ? LIMIT 1;
            """
        return try conn.queryOne(sql, submissionId) { r in
            let prompt = r.str(0).trimmed
            let essay = r.str(1).trimmed
            let allImages = WritingSubmission.decodeImagePaths(from: r.str(3))
            let cached = allImages.filter(isLocalAttachmentPresent).count
            let attemptStatus = AttemptStatus(rawValue: r.str(5)) ?? .active
            let isArchived = attemptStatus == .archived || matchKind == .archivedAttempt
            let reviewStr = r.str(8).trimmed
            let isGraded = r.str(6) == WritingStatus.graded.rawValue || r.optDbl(7) != nil || (!reviewStr.isEmpty && reviewStr != "{}")
            return PersistedCaptureRichness(
                score: CaptureRichnessScore.writingScore(
                    hasPrompt: !prompt.isEmpty, hasEssay: !essay.isEmpty, wordCount: max(0, r.i(2)),
                    imageCount: allImages.count, cachedMediaCount: cached
                ),
                essayNormalizedText: essay, hasUncachedMedia: cached < allImages.count,
                dedupMatchKind: isArchived ? .archivedAttempt : matchKind,
                matchedRecordId: submissionId, matchedFingerprint: DataDomainUtil.nonEmpty(r.str(4)),
                isArchivedMatch: isArchived, attemptStatus: isArchived ? .archived : .active,
                isGradedOrReviewed: isGraded, canonicalTestKey: r.str(9), canonicalUnitKey: r.str(10)
            )
        }
    }

    public func fetchExistingGuessedMap(forFingerprint fingerprint: String) throws -> [Int: Bool]? {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return nil }
        return try performRead { conn in
            guard let log = try findByExactOrNormalizedFingerprintUnlocked(
                table: "practice_logs", fingerprint: trimmed, on: conn
            ) else { return nil }
            var map: [Int: Bool] = [:]
            try conn.forEachRow("SELECT q_num, is_guessed FROM question_items WHERE log_id = ?;", log.id) { map[$0.i(0)] = $0.bool(1) }
            return map
        }
    }

    private func findDuplicateWritingSubmissionIdUnlocked(for draft: CapturedWritingDraft, on conn: SQLiteConnection) throws -> Int64? {
        let inEssay = Self.canonicalWritingComparisonText(draft.essayText)
        let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: .writing, taskType: draft.taskType
        )
        let resolved = CanonicalTestIdentity.resolveWriting(
            testName: draft.testName, taskType: draft.taskType, isMockHint: draft.isMock,
            sourceEntityId: draft.sourceEntityId, sourceUrl: draft.sourceUrl, captureFingerprint: draft.captureFingerprint
        )
        let inQId = resolved.sourceEntityId.isEmpty ? Self.extractKoolearnWritingQuestionId(from: draft.sourceUrl) : resolved.sourceEntityId
        let inPrompt = Self.canonicalWritingPromptKey(draft.promptText)
        let sql = """
        SELECT id, test_name, prompt_text, essay_text, source_url, capture_fingerprint,
               source_entity_id, canonical_test_key, canonical_unit_key
        FROM writing_submissions
        WHERE attempt_status = 'active' AND task_type = ?
        ORDER BY CASE WHEN status = 'graded' THEN 0 ELSE 1 END ASC, id DESC;
        """
        var foundId: Int64?
        try conn.forEachRow(sql, draft.taskType.rawValue) { r in
            guard foundId == nil else { return }
            let rowUrl = r.str(4), rowFp = r.str(5)
            guard !Self.hasConflictingAuthoritativeKey(
                incomingKey: inAuthKey, rowFingerprint: rowFp, rowUrl: rowUrl, skill: .writing, taskType: draft.taskType
            ) else { return }
            let rowUnitKey = r.str(8)
            let rowIsMock = rowUnitKey.hasPrefix("mock:") || CanonicalTestIdentity.isMockWriting(sourceUrl: rowUrl, captureFingerprint: rowFp)
            if rowIsMock != resolved.isMock { return }

            let rowEntity = DataDomainUtil.nonEmpty(r.str(6)) ?? Self.extractKoolearnWritingQuestionId(from: rowUrl)
            if let iq = inQId, let eq = rowEntity, iq != eq { return }
            let hasEntityMatch = (inQId != nil && rowEntity != nil && inQId == rowEntity)
            let rowTestKey = r.str(7)
            let hasTestKeyMatch = !resolved.canonicalTestKey.isEmpty && !rowTestKey.isEmpty && resolved.canonicalTestKey == rowTestKey
            if !resolved.canonicalTestKey.isEmpty && !rowTestKey.isEmpty && resolved.canonicalTestKey != rowTestKey { return }

            let rowEssay = Self.canonicalWritingComparisonText(r.str(3))
            let essayMatches = !inEssay.isEmpty && !rowEssay.isEmpty
                && (inEssay == rowEssay || (min(inEssay.count, rowEssay.count) >= 40 && (inEssay.contains(rowEssay) || rowEssay.contains(inEssay))))
            let rowPrompt = Self.canonicalWritingPromptKey(r.str(2))
            let hasPromptMatch = !inPrompt.isEmpty && !rowPrompt.isEmpty
                && (inPrompt == rowPrompt || inPrompt.contains(rowPrompt) || rowPrompt.contains(inPrompt))
            if !essayMatches && !hasEntityMatch && !hasTestKeyMatch { return }
            if !inPrompt.isEmpty && !rowPrompt.isEmpty && !hasPromptMatch && !hasEntityMatch && !hasTestKeyMatch { return }
            if !hasEntityMatch && !hasTestKeyMatch && inEssay.count < 20 && !hasPromptMatch { return }
            foundId = r.i64(0)
        }
        return foundId
    }

    private struct SpeakingDuplicateMatch {
        let sessionId: Int64, fingerprint: String, allMatchedAudioCached: Bool, singleSessionCovered: Bool
    }

    private func findDuplicateSpeakingSessionMatchUnlocked(
        for draft: CapturedSpeakingDraft, on conn: SQLiteConnection
    ) throws -> SpeakingDuplicateMatch? {
        let targets = draft.questions.filter(\.hasUserAudio).map { q in
            (sourceKeyLower: q.sourceQuestionKey.trimmed.lowercased(), part: min(3, max(1, q.part)),
             audioUrl: q.userAudioUrl.trimmed, audioLocal: q.userAudioLocalPath.trimmed)
        }
        guard !targets.isEmpty else { return nil }
        let incomingEntityId = DataDomainUtil.nonEmpty(draft.sourceEntityId)?.lowercased()
            ?? DataDomainUtil.nonEmpty(CanonicalTestIdentity.extractSourceEntityId(
                skill: .speaking, explicitEntityId: draft.sourceEntityId,
                fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl
            ))
        struct SessionAccum {
            let sessionId: Int64, isGraded: Bool, fingerprint: String
            var matchedIndices: Set<Int> = [], matchedCachedIndices: Set<Int> = [], totalRecordedTurns = 0
        }
        var bySession: [Int64: SessionAccum] = [:], coveredGlobally = Set<Int>(), cachedGlobally = Set<Int>()
        let sql = """
        SELECT t.session_id, s.status, s.capture_fingerprint, s.source_url,
               t.part, t.source_question_key, t.user_audio_url, t.user_audio_local_path, s.source_entity_id
        FROM speaking_turns t JOIN speaking_sessions s ON s.id = t.session_id
        WHERE s.attempt_status = 'active'
          AND (TRIM(t.user_audio_url) != '' OR TRIM(t.user_audio_local_path) != '');
        """
        try conn.forEachRow(sql) { r in
            let sid = r.i64(0), sessFp = r.str(2).trimmed, sessUrl = r.str(3).trimmed
            let turnPart = r.i(4), turnKeyLower = r.str(5).trimmed.lowercased()
            let turnAudioUrl = r.str(6).trimmed, turnAudioLocal = r.str(7).trimmed
            let rowStoredEnt = DataDomainUtil.nonEmpty(r.str(8))?.lowercased()
            var acc = bySession[sid] ?? SessionAccum(sessionId: sid, isGraded: r.str(1).trimmed.lowercased() == "graded", fingerprint: sessFp)
            acc.totalRecordedTurns += 1
            let turnLocalCached = !turnAudioLocal.isEmpty && isLocalAttachmentPresent(turnAudioLocal)
            var sessEntityIdCache: String??
            for (idx, target) in targets.enumerated() {
                guard Self.isSameSpeakingUserAudio(
                    existingUrl: turnAudioUrl, existingLocal: turnAudioLocal,
                    incomingUrl: target.audioUrl, incomingLocal: target.audioLocal, attachmentStore: attachmentStore
                ) else { continue }
                if !target.sourceKeyLower.isEmpty && !turnKeyLower.isEmpty {
                    guard target.sourceKeyLower == turnKeyLower else { continue }
                } else {
                    guard target.part == turnPart else { continue }
                    let rowEnt = sessEntityIdCache ?? {
                        let computed = rowStoredEnt ?? DataDomainUtil.nonEmpty(CanonicalTestIdentity.extractSourceEntityId(
                            skill: .speaking, fingerprint: sessFp, sourceUrl: sessUrl
                        ))
                        sessEntityIdCache = computed
                        return computed
                    }()
                    if let inEnt = incomingEntityId, let rowEnt, inEnt != rowEnt { continue }
                }
                acc.matchedIndices.insert(idx); coveredGlobally.insert(idx)
                if turnLocalCached { acc.matchedCachedIndices.insert(idx); cachedGlobally.insert(idx) }
            }
            bySession[sid] = acc
        }
        guard coveredGlobally.count == targets.count else { return nil }
        func rank(_ a: SessionAccum, _ b: SessionAccum) -> Bool {
            if a.isGraded != b.isGraded { return a.isGraded }
            if a.matchedIndices.count != b.matchedIndices.count { return a.matchedIndices.count > b.matchedIndices.count }
            if a.matchedCachedIndices.count != b.matchedCachedIndices.count { return a.matchedCachedIndices.count > b.matchedCachedIndices.count }
            return a.totalRecordedTurns != b.totalRecordedTurns ? a.totalRecordedTurns > b.totalRecordedTurns : a.sessionId > b.sessionId
        }
        if let best = bySession.values.filter({ $0.matchedIndices.count == targets.count }).sorted(by: rank).first {
            return SpeakingDuplicateMatch(
                sessionId: best.sessionId, fingerprint: best.fingerprint,
                allMatchedAudioCached: best.matchedCachedIndices.count == targets.count, singleSessionCovered: true
            )
        }
        guard let bestPartial = bySession.values.filter({ !$0.matchedIndices.isEmpty }).sorted(by: rank).first else { return nil }
        return SpeakingDuplicateMatch(
            sessionId: bestPartial.sessionId, fingerprint: bestPartial.fingerprint,
            allMatchedAudioCached: cachedGlobally.count == targets.count, singleSessionCovered: false
        )
    }

    private func fetchSpeakingPersistedRichnessUnlocked(
        sessionId: Int64,
        matchKind: PersistedCaptureMatchKind = .exactFingerprint,
        matchedFingerprint: String? = nil,
        speakingFallbackNeedsCacheBackfill: Bool = false,
        on conn: SQLiteConnection
    ) throws -> PersistedCaptureRichness? {
        let meta = try conn.queryOne(
            """
            SELECT attempt_status, status, band_overall, review_json, canonical_test_key, canonical_unit_key
            FROM speaking_sessions WHERE id = ? LIMIT 1;
            """, sessionId
        ) { r in
            let rev = r.str(3).trimmed
            return (
                status: AttemptStatus(rawValue: r.str(0)) ?? .active,
                isGraded: r.str(1) == SpeakingStatus.graded.rawValue || r.optDbl(2) != nil || (!rev.isEmpty && rev != "{}"),
                testKey: r.str(4), unitKey: r.str(5)
            )
        } ?? (status: .active, isGraded: false, testKey: "", unitKey: "")
        let turns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        var stamps: [String: PersistedSpeakingTurnStamp] = [:]
        var coveredParts = Set<Int>()
        stamps.reserveCapacity(turns.count)
        let ev = CaptureRichnessScore.evaluateSpeakingItems(turns, isCached: isLocalAttachmentPresent) { turn in
            let stamp = turn.audioStamp
            stamps[turn.normalizedMergeKey] = stamp
            if (1...3).contains(turn.part) { coveredParts.insert(turn.part) }
            return (
                turn.part, turn.examinerQuestion,
                stamp.questionAudioUrl, stamp.questionAudioLocalPath, stamp.userAudioUrl, stamp.userAudioLocalPath
            )
        }
        let isArchived = meta.status == .archived || matchKind == .archivedAttempt
        return PersistedCaptureRichness(
            score: ev.score, hasUncachedMedia: ev.hasUncachedMedia, speakingTurnStamps: stamps,
            dedupMatchKind: isArchived ? .archivedAttempt : matchKind,
            matchedRecordId: sessionId, matchedFingerprint: matchedFingerprint,
            speakingFallbackNeedsCacheBackfill: speakingFallbackNeedsCacheBackfill,
            isArchivedMatch: isArchived, attemptStatus: isArchived ? .archived : .active,
            isGradedOrReviewed: meta.isGraded, canonicalTestKey: meta.testKey, canonicalUnitKey: meta.unitKey,
            coveredParts: coveredParts
        )
    }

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
        is_guessed, auto_error_type, group_index, options_json, official_explanation
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """
    private static let insertQuestionItemSQL = "\(insertQuestionItemPrefixSQL) ON CONFLICT(log_id, q_num) DO NOTHING;"

    private func bindQuestionItemInsert(
        _ stmt: OpaquePointer, logId: Int64, item: CapturedQuestionDraft, trimExplanation: Bool = false
    ) {
        bindParams(
            stmt, logId, item.qNum, item.part, Self.normalizeStoredQuestionType(item.questionType), item.questionText,
            item.userAnswer, item.correctAnswer, item.isCorrect, item.isGuessed, item.autoErrorType,
            item.groupIndex, item.optionsJSON, trimExplanation ? item.officialExplanation.trimmed : item.officialExplanation
        )
    }

    private func isObjectiveGenuineRetakeUnlocked(
        existingLogId: Int64, draft: CapturedObjectiveTestDraft, preparedItems: [CapturedQuestionDraft], on conn: SQLiteConnection
    ) throws -> Bool {
        guard let exMeta = try conn.queryOne(
            """
            SELECT capture_fingerprint, source_url,
                   CASE WHEN EXISTS(SELECT 1 FROM question_items qi WHERE qi.log_id = practice_logs.id
                                    AND (TRIM(qi.agy_error_type) != '' OR TRIM(qi.agy_diagnosis) != ''
                                         OR TRIM(qi.evidence_anchor_json) NOT IN ('', '{}')))
                             OR EXISTS(SELECT 1 FROM review_drills rd WHERE rd.log_id = practice_logs.id)
                        THEN 1 ELSE 0 END
            FROM practice_logs WHERE id = ? LIMIT 1;
            """, existingLogId,
            map: { (fp: $0.str(0), url: $0.str(1), reviewed: $0.bool(2)) }
        ) else { return false }

        let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: draft.skill
        )
        let hasDistinctAuthKey = Self.hasConflictingAuthoritativeKey(
            incomingKey: inAuthKey, rowFingerprint: exMeta.fp, rowUrl: exMeta.url, skill: draft.skill
        )

        var existingUserAnswers: [Int: String] = [:]
        try conn.forEachRow("SELECT q_num, user_answer FROM question_items WHERE log_id = ?;", existingLogId) { r in
            existingUserAnswers[r.i(0)] = CaptureCanonicalIdentity.normalizeAnswerToken(r.str(1))
        }
        guard !existingUserAnswers.isEmpty else { return false }

        var overlapBothNonEmpty = 0, overlapMatched = 0, incomingNonEmpty = 0
        for item in preparedItems where item.qNum > 0 {
            let inU = CaptureCanonicalIdentity.normalizeAnswerToken(item.userAnswer)
            if !inU.isEmpty { incomingNonEmpty += 1 }
            if let exU = existingUserAnswers[item.qNum], !exU.isEmpty && !inU.isEmpty {
                overlapBothNonEmpty += 1
                if exU == inU { overlapMatched += 1 }
            }
        }
        let materiallyDifferent = overlapBothNonEmpty >= 3 && (overlapMatched * 5 < overlapBothNonEmpty * 4)
        let incomingSubstantive = incomingNonEmpty >= 3 || preparedItems.count >= existingUserAnswers.count
        if hasDistinctAuthKey && (exMeta.reviewed || (materiallyDifferent && incomingSubstantive)) {
            return true
        }
        if exMeta.reviewed && materiallyDifferent && incomingSubstantive {
            return true
        }
        return false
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

        let totalQuestions = draft.totalQuestions > 0 ? draft.totalQuestions : preparedItems.count
        let sanitizedBand = DataDomainUtil.clampedBand(draft.bandScore)
        let persistedBand: Double? = (totalQuestions > 0 && totalQuestions < BandCalculator.fullTestMinimumQuestions) ? nil : sanitizedBand
        let practicedDate = draft.practicedDate.trimmed.isEmpty ? DateFormatting.todayISODate() : draft.practicedDate
        let fp = draft.captureFingerprint.trimmed
        let coveredParts = Set(preparedItems.map(\.part).filter { $0 > 0 })
        let resolved = CanonicalTestIdentity.resolveObjective(
            testName: draft.testName, skill: draft.skill, totalQuestions: totalQuestions,
            coveredParts: coveredParts, bandScore: persistedBand, isMockHint: draft.isMock,
            sourceEntityId: draft.sourceEntityId, sourceUrl: draft.sourceUrl, captureFingerprint: fp
        )

        let writeDomains: CacheDomain = [.objectiveLogs, .questionItems, .materials, .dashboard]
        return try performWriteTx(invalidating: writeDomains, invalidateAttachments: true) { conn in
            if let existing = try findExistingObjectiveLogUnlocked(for: draft, skipExactFingerprint: false, on: conn) {
                // NEW-4: Revisiting an archived attempt returns immediately without modifying or resurrecting it!
                if existing.attemptStatus == .archived {
                    return existing.logId
                }
                let isSameAttempt = existing.matchKind == .exactFingerprint || existing.matchKind == .authoritativeAlias
                if !isSameAttempt, try isObjectiveGenuineRetakeUnlocked(
                    existingLogId: existing.logId, draft: draft, preparedItems: preparedItems, on: conn
                ) {
                    // Genuine retake: archive prior active row (preserving 100% of historical rows) and insert new active row atomically!
                    try conn.exec("UPDATE practice_logs SET attempt_status = 'archived' WHERE id = ?;", existing.logId)
                } else {
                    try mergeObjectiveTestIntoExistingLogUnlocked(
                        logId: existing.logId, draft: draft, preparedItems: preparedItems, totalQuestions: totalQuestions,
                        persistedBandScore: persistedBand, allowClearGuessed: allowClearGuessed, on: conn
                    )
                    return existing.logId
                }
            }
            // Final safety check before inserting active row against partial UNIQUE index
            if !resolved.canonicalTestKey.isEmpty,
               let conflictId = try conn.queryInt64(
                   """
                   SELECT id FROM practice_logs
                   WHERE attempt_status = 'active' AND skill = ? AND canonical_test_key = ? AND canonical_unit_key = ? LIMIT 1;
                   """, draft.skill.rawValue, resolved.canonicalTestKey, resolved.canonicalUnitKey
               )
            {
                try conn.exec("UPDATE practice_logs SET attempt_status = 'archived' WHERE id = ?;", conflictId)
            }
            let effectiveRaw = !preparedItems.isEmpty ? preparedItems.filter(\.isCorrect).count : draft.rawScore
            let logSQL = """
            INSERT INTO practice_logs (
                practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active');
            """
            try conn.exec(
                logSQL, practicedDate, draft.skill.rawValue, draft.testName,
                effectiveRaw, persistedBand, fp, draft.sourceUrl.trimmed,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId
            )
            let logId = sqlite3_last_insert_rowid(conn.handle)
            try conn.execBatch(Self.insertQuestionItemSQL, items: preparedItems) { bindQuestionItemInsert($0, logId: logId, item: $1) }
            try upsertPracticeMaterialsUnlocked(logId: logId, materials: draft.materials, on: conn)
            return logId
        }
    }

    private func mergeObjectiveTestIntoExistingLogUnlocked(
        logId: Int64, draft: CapturedObjectiveTestDraft, preparedItems: [CapturedQuestionDraft],
        totalQuestions: Int, persistedBandScore: Double?, allowClearGuessed: Bool, on conn: SQLiteConnection
    ) throws {
        let headerSQL = """
            SELECT test_name, raw_score, band_score,
                   (SELECT COUNT(*) FROM question_items WHERE log_id = practice_logs.id),
                   source_url, capture_fingerprint,
                   canonical_test_key, canonical_unit_key, source_entity_id
            FROM practice_logs WHERE id = ?;
            """
        let h = try conn.queryOne(headerSQL, logId) { r in
            (testName: r.str(0), rawScore: r.optInt(1), bandScore: r.optDbl(2),
             totalQuestions: r.i(3), sourceUrl: r.str(4), fingerprint: r.str(5),
             canonicalTestKey: r.str(6), canonicalUnitKey: r.str(7), sourceEntityId: r.str(8))
        } ?? (
            testName: "", rawScore: nil, bandScore: nil, totalQuestions: 0, sourceUrl: "", fingerprint: "",
            canonicalTestKey: "", canonicalUnitKey: "", sourceEntityId: ""
        )

        // D7: Upgrade empty/degraded user_answer, correct_answer, is_correct, question_text, official_explanation
        // while strictly preserving authentic non-empty answers, is_guessed, agy_error_type, agy_diagnosis, evidence_anchor_json!
        let guessedClause = allowClearGuessed
            ? """
            is_guessed = CASE WHEN (CASE WHEN (TRIM(user_answer) = '' AND TRIM(excluded.user_answer) != '') OR (TRIM(correct_answer) = '' AND TRIM(excluded.correct_answer) != '') THEN excluded.is_correct ELSE is_correct END) = 1 THEN excluded.is_guessed ELSE 0 END,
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
            question_text = CASE
                WHEN TRIM(question_text) = '' AND TRIM(excluded.question_text) != '' THEN excluded.question_text
                WHEN LENGTH(TRIM(question_text)) < 12 AND LENGTH(TRIM(excluded.question_text)) > LENGTH(TRIM(question_text))
                     THEN excluded.question_text
                ELSE question_text END,
            user_answer = CASE WHEN TRIM(user_answer) = '' AND TRIM(excluded.user_answer) != ''
                THEN excluded.user_answer ELSE user_answer END,
            correct_answer = CASE WHEN TRIM(correct_answer) = '' AND TRIM(excluded.correct_answer) != ''
                THEN excluded.correct_answer ELSE correct_answer END,
            is_correct = CASE
                WHEN (TRIM(user_answer) = '' AND TRIM(excluded.user_answer) != '')
                     OR (TRIM(correct_answer) = '' AND TRIM(excluded.correct_answer) != '')
                THEN excluded.is_correct ELSE is_correct END,
            group_index = COALESCE(group_index, excluded.group_index),
            options_json = CASE WHEN TRIM(options_json) IN ('', '[]') AND TRIM(excluded.options_json) NOT IN ('', '[]')
                THEN excluded.options_json ELSE options_json END,
            official_explanation = CASE
                WHEN TRIM(official_explanation) = '' AND TRIM(excluded.official_explanation) != '' THEN excluded.official_explanation
                WHEN LENGTH(TRIM(excluded.official_explanation)) > LENGTH(TRIM(official_explanation)) + 20
                     THEN excluded.official_explanation
                ELSE official_explanation END,
            \(guessedClause);
        """
        try conn.execBatch(upsertItemSQL, items: preparedItems) {
            bindQuestionItemInsert($0, logId: logId, item: $1, trimExplanation: true)
        }

        // D7: Recompute raw_score, total_questions, covered_parts, and band_score directly from question_items!
        let mergedStats = try conn.queryOne(
            """
            SELECT COUNT(*),
                   COALESCE(SUM(CASE WHEN is_correct != 0 THEN 1 ELSE 0 END), 0),
                   COALESCE(MAX(CASE WHEN part = 1 THEN 1 ELSE 0 END), 0)
                   + COALESCE(MAX(CASE WHEN part = 2 THEN 2 ELSE 0 END), 0)
                   + COALESCE(MAX(CASE WHEN part = 3 THEN 4 ELSE 0 END), 0)
                   + COALESCE(MAX(CASE WHEN part = 4 THEN 8 ELSE 0 END), 0)
            FROM question_items WHERE log_id = ?;
            """, logId
        ) { (total: $0.i(0), correct: $0.i(1), partsMask: $0.i(2)) } ?? (total: 0, correct: 0, partsMask: 0)

        let effectiveTotal = mergedStats.total > 0 ? mergedStats.total : max(totalQuestions, h.totalQuestions)
        let resolvedRawScore: Int? = mergedStats.total > 0 ? mergedStats.correct : (totalQuestions >= h.totalQuestions ? draft.rawScore : h.rawScore)
        let resolvedBand: Double?
        if effectiveTotal >= BandCalculator.fullTestMinimumQuestions {
            if let explicitBand = persistedBandScore ?? h.bandScore {
                resolvedBand = explicitBand
            } else if let raw = resolvedRawScore {
                resolvedBand = try? BandCalculator.fullTestBandScore(skill: draft.skill, rawScore: raw, totalQuestions: effectiveTotal)
            } else {
                resolvedBand = nil
            }
        } else {
            resolvedBand = nil
        }

        let resolvedTitle = Self.pickRicherTitle(
            existing: h.testName, incoming: draft.testName, mergedTotalQuestions: effectiveTotal, skill: draft.skill
        )
        let trimmedUrl = draft.sourceUrl.trimmed
        let resolvedUrl = (h.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : h.sourceUrl
        let resolvedFp = try promotedCaptureFingerprintUnlocked(
            table: "practice_logs", rowId: logId, existing: h.fingerprint,
            incoming: draft.captureFingerprint, skill: draft.skill, on: conn
        )
        let mergedCovered = Set(Self.decodePartsMask(mergedStats.partsMask))
        let resolvedId = CanonicalTestIdentity.resolveObjective(
            testName: resolvedTitle, skill: draft.skill, totalQuestions: effectiveTotal,
            coveredParts: mergedCovered, bandScore: resolvedBand, isMockHint: draft.isMock,
            sourceEntityId: !draft.sourceEntityId.trimmed.isEmpty ? draft.sourceEntityId : h.sourceEntityId,
            sourceUrl: resolvedUrl, captureFingerprint: resolvedFp
        )
        var finalTestKey = resolvedId.canonicalTestKey.isEmpty ? h.canonicalTestKey : resolvedId.canonicalTestKey
        var finalUnitKey = resolvedId.canonicalUnitKey.isEmpty ? h.canonicalUnitKey : resolvedId.canonicalUnitKey
        let finalEntityId = !h.sourceEntityId.isEmpty ? h.sourceEntityId : resolvedId.sourceEntityId
        if !finalTestKey.isEmpty && (finalTestKey != h.canonicalTestKey || finalUnitKey != h.canonicalUnitKey) {
            let collides = try conn.queryInt64(
                """
                SELECT id FROM practice_logs
                WHERE attempt_status = 'active' AND skill = ? AND canonical_test_key = ? AND canonical_unit_key = ? AND id != ? LIMIT 1;
                """, draft.skill.rawValue, finalTestKey, finalUnitKey, logId
            ) != nil
            if collides {
                finalTestKey = h.canonicalTestKey
                finalUnitKey = h.canonicalUnitKey
            }
        }

        let updateLogSQL = """
        UPDATE practice_logs SET test_name = ?, raw_score = ?, band_score = ?, source_url = ?, capture_fingerprint = ?,
            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?
        WHERE id = ?;
        """
        try conn.exec(
            updateLogSQL, resolvedTitle, resolvedRawScore, resolvedBand, resolvedUrl, resolvedFp,
            finalTestKey, finalUnitKey, finalEntityId, logId
        )
        try upsertPracticeMaterialsUnlocked(logId: logId, materials: draft.materials, on: conn)
    }

    @discardableResult
    public func saveWritingCapture(_ draft: CapturedWritingDraft) throws -> Int64 {
        let fp = draft.captureFingerprint.trimmed
        let trimmedUrl = draft.sourceUrl.trimmed
        let incomingImages = Self.normalizeWritingImages(
            primaryLocal: draft.imagePath, primaryRemote: draft.imageUrl,
            extraLocals: draft.extraImagePaths, extraRemotes: draft.extraImageUrls
        )
        let practicedDate = DateFormatting.todayISODate()
        let resolved = CanonicalTestIdentity.resolveWriting(
            testName: draft.testName, taskType: draft.taskType, isMockHint: draft.isMock,
            sourceEntityId: draft.sourceEntityId, sourceUrl: trimmedUrl, captureFingerprint: fp
        )

        return try performWriteTx(invalidating: [.writing, .dashboard], invalidateAttachments: true) { conn in
            // Step 1: Exact/normalized FP scoped by task_type across active + archived (D3 + NEW-4)
            // Mutable Writing FPs (`:note:` reused by Koolearn saveUserNote, or `:hash:`) must still evaluate
            // genuine retakes on graded rows, whereas immutable `:result:`/`:report:` (or legacy opaque FPs) stay bound to their attempt.
            let fpLower = fp.lowercased()
            let isMutableWritingFp = fpLower.hasPrefix("koolearn:writing:note:") || fpLower.hasPrefix("koolearn:writing:hash:")
            var matched: (id: Int64, attemptStatus: AttemptStatus, isSameAttemptKey: Bool)?
            if let exact = try findByExactOrNormalizedFingerprintUnlocked(
                table: "writing_submissions", fingerprint: fp,
                scopeColumn: "task_type", scopeValue: draft.taskType.rawValue,
                preferredUnitKey: resolved.canonicalUnitKey, on: conn
            ) {
                matched = (exact.id, exact.attemptStatus, !isMutableWritingFp)
            } else if let alias = try findAuthoritativeWritingAliasUnlocked(for: draft, on: conn) {
                matched = (alias.id, alias.attemptStatus, !isMutableWritingFp)
            } else if let canonId = try findActiveCanonicalWritingSubmissionIdUnlocked(
                taskType: draft.taskType, resolved: resolved, on: conn
            ) {
                matched = (canonId, .active, false)
            } else if let dupId = try findDuplicateWritingSubmissionIdUnlocked(for: draft, on: conn) {
                matched = (dupId, .active, false)
            }

            if let matched {
                // NEW-4: Archived revisit returns immediately without modifying or resurrecting
                if matched.attemptStatus == .archived { return matched.id }
                if let ex = try conn.queryOne(
                    "SELECT \(Self.writingSubmissionSelectColumnsSQL) FROM writing_submissions WHERE id = ?;", matched.id,
                    map: readWritingSubmissionRow
                ) {
                    let hasAgyReview = ex.status == .graded || ex.bandOverall != nil
                        || (ex.reviewJSON.trimmed != "" && ex.reviewJSON.trimmed != "{}")
                    let inET = draft.essayText.trimmed, exET = ex.essayText.trimmed
                    let inCanon = Self.canonicalWritingComparisonText(inET)
                    let exCanon = Self.canonicalWritingComparisonText(exET)
                    let inWords = draft.wordCount > 0
                        ? draft.wordCount : inET.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
                    let isTruncatedSnippet = !exCanon.isEmpty && exCanon.contains(inCanon) && inCanon.count < exCanon.count
                    let isSubstantiveEssay = !inCanon.isEmpty && !isTruncatedSnippet && (
                        (inCanon.count >= 80 && inCanon.count >= exCanon.count)
                        || (inWords >= 25 && inCanon.count >= 120 && (exCanon.count < 200 || inCanon.count * 2 >= exCanon.count))
                    )
                    let sameOrSubsetEssay = inCanon.isEmpty || exCanon.isEmpty || inCanon == exCanon
                        || (min(inCanon.count, exCanon.count) >= 40 && (inCanon.contains(exCanon) || exCanon.contains(inCanon)))
                    let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                        fingerprint: fp, sourceUrl: trimmedUrl, skill: .writing, taskType: draft.taskType
                    )
                    let hasDistinctAuthKey = Self.hasConflictingAuthoritativeKey(
                        incomingKey: inAuthKey, rowFingerprint: ex.captureFingerprint, rowUrl: ex.sourceUrl,
                        skill: .writing, taskType: draft.taskType
                    )

                    // Genuine retake: materially different SUBSTANTIVE essay on graded row or distinct authoritative attempt!
                    // Degraded/truncated snippets (e.g. 20-char/3-word DOM noise) must NEVER archive a persisted essay.
                    if !matched.isSameAttemptKey && !sameOrSubsetEssay && isSubstantiveEssay && (hasAgyReview || hasDistinctAuthKey) {
                        try conn.exec("UPDATE writing_submissions SET attempt_status = 'archived' WHERE id = ?;", ex.id)
                    } else {
                        var (testName, prompt, essay, wordCount, durationSec) = (
                            ex.testName, ex.promptText, ex.essayText, ex.wordCount, ex.durationSec
                        )
                        if !hasAgyReview {
                            testName = Self.pickRicherTitle(existing: ex.testName, incoming: draft.testName, skill: .writing)
                            let inPT = draft.promptText.trimmed, exPT = ex.promptText.trimmed
                            let inPK = Self.canonicalWritingPromptKey(inPT)
                            if !inPK.isEmpty && inPK == Self.canonicalWritingPromptKey(exPT) {
                                let inP = Self.writingParagraphCount(inPT), exP = Self.writingParagraphCount(exPT)
                                if (inP != exP && inP > exP) || (inP == exP && inPT.count >= exPT.count) { prompt = draft.promptText }
                            } else if !inPT.isEmpty && inPT.count >= exPT.count {
                                prompt = draft.promptText
                            }
                            // D3: Never overwrite a fuller essay with a degraded/truncated snippet (e.g. 20-char capture or substring),
                            // while still allowing genuine substantial ungraded revisions (e.g. tightening 280 words -> 240 words).
                            let isSubstantialUngradedRevision = !isTruncatedSnippet
                                && inWords >= 25 && inCanon.count >= 120
                                && (exCanon.count < 200 || inCanon.count * 2 >= exCanon.count)
                            if !inCanon.isEmpty && inCanon == exCanon {
                                if Self.writingParagraphCount(inET) > Self.writingParagraphCount(exET) {
                                    (essay, wordCount) = (draft.essayText, inWords)
                                } else if ex.wordCount <= 0 { wordCount = inWords }
                            } else if !inET.isEmpty && (exET.isEmpty || inET.count > exET.count
                                || (inET.count == exET.count && Self.writingParagraphCount(inET) > Self.writingParagraphCount(exET))
                                || isSubstantialUngradedRevision)
                            {
                                (essay, wordCount) = (draft.essayText, inWords)
                            }
                            durationSec = max(draft.durationSec, ex.durationSec)
                        }
                        let mergedImages = Self.mergeWritingImages(existing: ex.imagePaths, incoming: incomingImages)
                        let sourceUrl = (ex.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : ex.sourceUrl
                        let resolvedFp = try promotedCaptureFingerprintUnlocked(
                            table: "writing_submissions", rowId: ex.id, existing: ex.captureFingerprint,
                            incoming: fp, skill: .writing, on: conn
                        )
                        let mergedId = CanonicalTestIdentity.resolveWriting(
                            testName: testName, taskType: draft.taskType, isMockHint: ex.isMock || draft.isMock,
                            sourceEntityId: !ex.sourceEntityId.isEmpty ? ex.sourceEntityId : resolved.sourceEntityId,
                            sourceUrl: sourceUrl, captureFingerprint: resolvedFp
                        )
                        var finalTestKey = mergedId.canonicalTestKey.isEmpty ? ex.canonicalTestKey : mergedId.canonicalTestKey
                        var finalUnitKey = mergedId.canonicalUnitKey.isEmpty ? ex.canonicalUnitKey : mergedId.canonicalUnitKey
                        let finalEntityId = !ex.sourceEntityId.isEmpty ? ex.sourceEntityId : mergedId.sourceEntityId
                        if !finalTestKey.isEmpty && (finalTestKey != ex.canonicalTestKey || finalUnitKey != ex.canonicalUnitKey) {
                            let collides = try conn.queryInt64(
                                """
                                SELECT id FROM writing_submissions
                                WHERE attempt_status = 'active' AND task_type = ? AND canonical_test_key = ?
                                  AND canonical_unit_key = ? AND id != ? LIMIT 1;
                                """, draft.taskType.rawValue, finalTestKey, finalUnitKey, ex.id
                            ) != nil
                            if collides {
                                finalTestKey = ex.canonicalTestKey
                                finalUnitKey = ex.canonicalUnitKey
                            }
                        }
                        let updateSQL = """
                        UPDATE writing_submissions SET test_name = ?, prompt_text = ?, image_paths_json = ?,
                            essay_text = ?, word_count = ?, duration_sec = ?, source_url = ?, capture_fingerprint = ?,
                            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?
                        WHERE id = ?;
                        """
                        try conn.exec(
                            updateSQL, testName, prompt, WritingSubmission.encodeImagePaths(mergedImages),
                            essay, wordCount, durationSec, sourceUrl, resolvedFp,
                            finalTestKey, finalUnitKey, finalEntityId, ex.id
                        )
                        return ex.id
                    }
                }
            }

            if !resolved.canonicalTestKey.isEmpty,
               let conflictId = try conn.queryInt64(
                   """
                   SELECT id FROM writing_submissions
                   WHERE attempt_status = 'active' AND task_type = ? AND canonical_test_key = ? AND canonical_unit_key = ? LIMIT 1;
                   """, draft.taskType.rawValue, resolved.canonicalTestKey, resolved.canonicalUnitKey
               )
            {
                try conn.exec("UPDATE writing_submissions SET attempt_status = 'archived' WHERE id = ?;", conflictId)
            }
            let insertSQL = """
            INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, image_paths_json,
                essay_text, word_count, duration_sec, status, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'submitted', ?, ?, ?, ?, ?, 'active');
            """
            try conn.exec(
                insertSQL, practicedDate, draft.taskType.rawValue, draft.testName, draft.promptText,
                WritingSubmission.encodeImagePaths(incomingImages), draft.essayText,
                draft.wordCount, draft.durationSec, fp, trimmedUrl,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId
            )
            return sqlite3_last_insert_rowid(conn.handle)
        }
    }

    private static func normalizeWritingImages(
        primaryLocal: String, primaryRemote: String, extraLocals: [String], extraRemotes: [String]
    ) -> [String] {
        var seen = Set<String>()
        var results: [String] = []
        let primary = DataDomainUtil.nonEmpty(primaryLocal) ?? primaryRemote.trimmed
        if !primary.isEmpty, seen.insert(primary).inserted { results.append(primary) }
        for idx in 0..<max(extraLocals.count, extraRemotes.count) {
            let local = idx < extraLocals.count ? extraLocals[idx].trimmed : ""
            let remote = idx < extraRemotes.count ? extraRemotes[idx].trimmed : ""
            let candidate = !local.isEmpty ? local : remote
            if !candidate.isEmpty, seen.insert(candidate).inserted { results.append(candidate) }
        }
        return results
    }

    private static func mergeWritingImages(existing: [String], incoming: [String]) -> [String] {
        let exLocals = existing.filter { !DataDomainUtil.isRemoteURL($0) }
        let inLocals = incoming.filter { !DataDomainUtil.isRemoteURL($0) }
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
        return LenientJSON.dedupTrimmedStrings(chosen)
    }

    private static func deriveSpeakingPartScope(parts: Set<Int>, fallback: String = "") -> String {
        let s = parts.filter { (1...3).contains($0) }.sorted()
        return s == [1, 2, 3] ? "full" : (s.isEmpty ? fallback.trimmed : "part" + s.map(String.init).joined(separator: "_"))
    }

    private func upsertSpeakingCaptureTurnsUnlocked(
        sessionId: Int64, existingTurns: [SpeakingTurn], questions: [CapturedSpeakingQuestionDraft],
        sessionIsGraded: Bool = false, on conn: SQLiteConnection
    ) throws -> Set<Int> {
        let exByKey = Self.indexSpeakingTurnsByKey(existingTurns)
        var allParts = Set(existingTurns.map(\.part)), touchedIds = Set<Int64>()
        var maxOrderByPart: [Int: Int] = [:]
        for t in existingTurns { maxOrderByPart[t.part] = max(maxOrderByPart[t.part] ?? 0, t.turnOrder) }

        // Deduplicate incoming batch by lowercase source_question_key to avoid intra-batch UNIQUE conflicts on idx_sturns_session_qkey_uniq
        var dedupedQuestions: [CapturedSpeakingQuestionDraft] = []
        var seenIncomingKeys: [String: Int] = [:]
        for q in questions {
            let k = q.sourceQuestionKey.trimmed.lowercased()
            if !k.isEmpty, let prevIdx = seenIncomingKeys[k] {
                let prev = dedupedQuestions[prevIdx]
                if (!prev.hasUserAudio && q.hasUserAudio)
                    || (prev.userAudioLocalPath.trimmed.isEmpty && !q.userAudioLocalPath.trimmed.isEmpty)
                    || (prev.examinerQuestion.trimmed.count < q.examinerQuestion.trimmed.count)
                {
                    dedupedQuestions[prevIdx] = q
                }
            } else {
                if !k.isEmpty { seenIncomingKeys[k] = dedupedQuestions.count }
                dedupedQuestions.append(q)
            }
        }

        func keepOrLocal(_ existing: String?, _ incoming: String) -> String {
            guard let existing else { return incoming }
            let ex = existing.trimmed
            return (!incoming.isEmpty && (ex.isEmpty || DataDomainUtil.isRemoteURL(ex))) ? incoming : existing
        }
        try conn.execBatch(Self.upsertSpeakingTurnSQL, items: dedupedQuestions) { stmt, q in
            let part = min(3, max(1, q.part))
            allParts.insert(part)
            let inKey = q.sourceQuestionKey.trimmed, inQ = q.examinerQuestion.trimmed
            let inQU = q.questionAudioUrl.trimmed, inQL = q.questionAudioLocalPath.trimmed
            let inUU = q.userAudioUrl.trimmed, inUL = q.userAudioLocalPath.trimmed
            let inTr = q.userTranscript.trimmed
            let matchedByKey = existingTurns.isEmpty ? nil : Self.matchExistingSpeakingTurn(
                in: existingTurns, byKey: exByKey, key: inKey, part: part, order: q.turnOrder, question: inQ
            )
            let ex: SpeakingTurn? = matchedByKey ?? {
                guard !inUU.isEmpty || !inUL.isEmpty else { return nil }
                return existingTurns.first { cand in
                    !touchedIds.contains(cand.id)
                        && cand.part == part
                        && Self.isSameSpeakingUserAudio(
                            existingUrl: cand.userAudioUrl, existingLocal: cand.userAudioLocalPath,
                            incomingUrl: inUU, incomingLocal: inUL, attachmentStore: attachmentStore
                        )
                }
            }()
            var changed = false
            if let ex {
                touchedIds.insert(ex.id)
                let sameAudio = Self.isSameSpeakingUserAudio(
                    existingUrl: ex.userAudioUrl, existingLocal: ex.userAudioLocalPath,
                    incomingUrl: inUU, incomingLocal: inUL, attachmentStore: attachmentStore
                )
                // D4/D11: Forbid wiping graded turn's user_transcript / analysis_json / audio during in-place enrichment!
                changed = !sessionIsGraded && !sameAudio && ex.audioStamp.hasUserAudioChanged(comparedTo: q.audioStamp)
            }
            let resolvedOrder: Int
            if let existingOrder = ex?.turnOrder {
                resolvedOrder = existingOrder
            } else if q.turnOrder > 0 && !existingTurns.contains(where: { $0.part == part && $0.turnOrder == q.turnOrder }) {
                resolvedOrder = q.turnOrder
                maxOrderByPart[part] = max(maxOrderByPart[part] ?? 0, q.turnOrder)
            } else {
                let nextOrder = (maxOrderByPart[part] ?? 0) + 1
                maxOrderByPart[part] = nextOrder
                resolvedOrder = nextOrder
            }
            let mergedQ = ex.map {
                (!inQ.isEmpty && ($0.examinerQuestion.trimmed.isEmpty || inQ.count > $0.examinerQuestion.trimmed.count))
                    ? inQ : $0.examinerQuestion
            } ?? inQ
            let uDur = changed ? q.userAudioDurationSec : (ex?.userAudioDurationSec ?? q.userAudioDurationSec)
            Self.bindSpeakingTurnUpsert(
                stmt, id: ex?.id, sessionId: sessionId, part: ex?.part ?? part, turnOrder: resolvedOrder,
                sourceKey: DataDomainUtil.nonEmpty(ex?.sourceQuestionKey) ?? inKey, question: mergedQ,
                qUrl: DataDomainUtil.nonEmpty(ex?.questionAudioUrl) ?? inQU, qLocal: keepOrLocal(ex?.questionAudioLocalPath, inQL),
                qDur: ex?.questionAudioDurationSec ?? q.questionAudioDurationSec,
                uUrl: changed ? (!inUU.isEmpty ? inUU : (ex?.userAudioUrl ?? "")) : (DataDomainUtil.nonEmpty(ex?.userAudioUrl) ?? inUU),
                uLocal: changed ? inUL : keepOrLocal(ex?.userAudioLocalPath, inUL), uDur: uDur,
                transcript: changed ? inTr : (DataDomainUtil.nonEmpty(ex?.userTranscript) ?? inTr),
                analysisJSON: changed ? "{}" : (ex?.analysisJSON ?? "{}"),
                modelText: ex?.modelAnswerText ?? "", modelAudioLocal: ex?.modelAnswerAudioLocalPath ?? "",
                modelAudioDur: ex?.modelAnswerAudioDurationSec
            )
        }
        return allParts
    }

    private func isSpeakingGenuineRetake(
        existingSession exSess: SpeakingSession, existingTurns exTurns: [SpeakingTurn], draft: CapturedSpeakingDraft
    ) -> Bool {
        let recordedIncoming = draft.questions.filter(\.hasUserAudio)
        guard !recordedIncoming.isEmpty, !exTurns.isEmpty else { return false }
        let exByKey = Self.indexSpeakingTurnsByKey(exTurns)
        var anySameAudio = false, allAlreadyPresent = true, hasReplacedAudio = false

        for q in recordedIncoming {
            let part = min(3, max(1, q.part))
            let matchedTurn = Self.matchExistingSpeakingTurn(
                in: exTurns, byKey: exByKey, key: q.sourceQuestionKey.trimmed, part: part, order: q.turnOrder, question: q.examinerQuestion
            )
            let sameAnywhere = exTurns.contains { cand in
                Self.isSameSpeakingUserAudio(
                    existingUrl: cand.userAudioUrl, existingLocal: cand.userAudioLocalPath,
                    incomingUrl: q.userAudioUrl, incomingLocal: q.userAudioLocalPath, attachmentStore: attachmentStore
                )
            }
            if sameAnywhere {
                anySameAudio = true
            } else {
                allAlreadyPresent = false
                if let matchedTurn, matchedTurn.hasUserAudio, matchedTurn.audioStamp.hasUserAudioChanged(comparedTo: q.audioStamp) {
                    hasReplacedAudio = true
                }
            }
        }
        guard hasReplacedAudio && !allAlreadyPresent else { return false }
        let isGradedOrReviewed = exSess.status == .graded || exSess.bandOverall != nil
            || (exSess.reviewJSON.trimmed != "" && exSess.reviewJSON.trimmed != "{}")
        if isGradedOrReviewed { return true }
        let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: .speaking
        )
        let hasDistinctAuthKey = Self.hasConflictingAuthoritativeKey(
            incomingKey: inAuthKey, rowFingerprint: exSess.captureFingerprint, rowUrl: exSess.sourceUrl, skill: .speaking
        )
        return hasDistinctAuthKey && !anySameAudio
    }

    @discardableResult
    public func saveSpeakingCapture(_ draft: CapturedSpeakingDraft) throws -> Int64 {
        let fp = draft.captureFingerprint.trimmed
        let trimmedUrl = draft.sourceUrl.trimmed
        let topicTitle = DataDomainUtil.nonEmpty(draft.topicTitle) ?? "口语练习"
        let practicedDate = DataDomainUtil.nonEmpty(draft.practicedDate) ?? DateFormatting.todayISODate()
        let incomingParts = Set(draft.questions.map(\.part)).filter { (1...3).contains($0) }
        let partScope = DataDomainUtil.nonEmpty(draft.partScope) ?? Self.deriveSpeakingPartScope(parts: incomingParts)
        let resolved = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: topicTitle, partScope: partScope, coveredParts: incomingParts, isMockHint: draft.isMock,
            sourceEntityId: draft.sourceEntityId, sourceUrl: trimmedUrl, captureFingerprint: fp
        )

        return try performWriteTx(invalidating: [.speaking, .dashboard], invalidateAttachments: true) { conn in
            // Step 1 & 2: Exact FP & Authoritative Alias across active + archived (NEW-4)
            // Entity-scoped Speaking FPs (`q:<id>` / `part23:<id>`) are NOT immutable attempt IDs, so exact matches on
            // them must still evaluate `isSpeakingGenuineRetake` when a graded session is retaken with new audio.
            let isAuthoritativeSpeakingAttempt = CaptureCanonicalIdentity.isAuthoritativeFingerprint(fp, skill: .speaking)
            var matched: (id: Int64, attemptStatus: AttemptStatus, isSameAttemptKey: Bool, isCrossSessionAudioDup: Bool)?
            if let exact = try findByExactOrNormalizedFingerprintUnlocked(
                table: "speaking_sessions", fingerprint: fp, on: conn
            ) {
                matched = (exact.id, exact.attemptStatus, isAuthoritativeSpeakingAttempt, false)
            } else if let alias = try findAuthoritativeSpeakingAliasUnlocked(for: draft, on: conn) {
                matched = (alias.id, alias.attemptStatus, true, false)
            } else if let canon = try findActiveCanonicalSpeakingSessionUnlocked(resolved: resolved, on: conn) {
                matched = (canon.id, .active, false, false)
            } else if let dup = try findDuplicateSpeakingSessionMatchUnlocked(for: draft, on: conn) {
                // NEW-3: Align with fetchPersistedCaptureRichness! Never create a 3rd duplicate row if audio is already persisted.
                matched = (dup.sessionId, .active, dup.singleSessionCovered, !dup.singleSessionCovered)
            }

            if let matched {
                // NEW-4: Archived revisit returns immediately without modifying or resurrecting
                if matched.attemptStatus == .archived { return matched.id }
                // NEW-3: Cross-session already-covered audio returns existing session without duplicating
                if matched.isCrossSessionAudioDup { return matched.id }
                if let exSess = try fetchSpeakingSessionUnlocked(id: matched.id, on: conn) {
                    let exTurns = try fetchSpeakingTurnsUnlocked(sessionId: exSess.id, on: conn)
                    if !matched.isSameAttemptKey && isSpeakingGenuineRetake(existingSession: exSess, existingTurns: exTurns, draft: draft) {
                        // Genuine retake on graded/distinct session: archive previous active row atomically!
                        try conn.exec("UPDATE speaking_sessions SET attempt_status = 'archived' WHERE id = ?;", exSess.id)
                    } else {
                        let mergedParts = try upsertSpeakingCaptureTurnsUnlocked(
                            sessionId: exSess.id, existingTurns: exTurns, questions: draft.questions,
                            sessionIsGraded: exSess.status == .graded, on: conn
                        )
                        let resolvedTitle = (exSess.status == .graded && !exSess.topicTitle.trimmed.isEmpty)
                            ? exSess.topicTitle : Self.pickRicherTitle(existing: exSess.topicTitle, incoming: topicTitle, skill: .speaking)
                        let resolvedScope = Self.deriveSpeakingPartScope(
                            parts: mergedParts, fallback: exSess.partScope.isEmpty ? partScope : exSess.partScope
                        )
                        let resolvedUrl = (exSess.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : exSess.sourceUrl
                        let resolvedFp = try promotedCaptureFingerprintUnlocked(
                            table: "speaking_sessions", rowId: exSess.id, existing: exSess.captureFingerprint,
                            incoming: fp, skill: .speaking, on: conn
                        )
                        let mergedResolved = CanonicalTestIdentity.resolveSpeaking(
                            topicTitle: resolvedTitle, partScope: resolvedScope, coveredParts: mergedParts, isMockHint: draft.isMock,
                            sourceEntityId: !exSess.sourceEntityId.isEmpty ? exSess.sourceEntityId : resolved.sourceEntityId,
                            sourceUrl: resolvedUrl, captureFingerprint: resolvedFp
                        )
                        var finalTestKey = mergedResolved.canonicalTestKey.isEmpty ? exSess.canonicalTestKey : mergedResolved.canonicalTestKey
                        var finalUnitKey = mergedResolved.canonicalUnitKey.isEmpty ? exSess.canonicalUnitKey : mergedResolved.canonicalUnitKey
                        let finalEntityId = !exSess.sourceEntityId.isEmpty ? exSess.sourceEntityId : mergedResolved.sourceEntityId
                        if !finalTestKey.isEmpty && (finalTestKey != exSess.canonicalTestKey || finalUnitKey != exSess.canonicalUnitKey) {
                            let collides = try conn.queryInt64(
                                """
                                SELECT id FROM speaking_sessions
                                WHERE attempt_status = 'active' AND canonical_test_key = ? AND canonical_unit_key = ? AND id != ? LIMIT 1;
                                """, finalTestKey, finalUnitKey, exSess.id
                            ) != nil
                            if collides {
                                finalTestKey = exSess.canonicalTestKey
                                finalUnitKey = exSess.canonicalUnitKey
                            }
                        }
                        let updateSessSQL = """
                        UPDATE speaking_sessions SET topic_title = ?, part_scope = ?, source_url = ?, capture_fingerprint = ?,
                            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?
                        WHERE id = ?;
                        """
                        try conn.exec(
                            updateSessSQL, resolvedTitle, resolvedScope, resolvedUrl, resolvedFp,
                            finalTestKey, finalUnitKey, finalEntityId, exSess.id
                        )
                        return exSess.id
                    }
                }
            }

            if !resolved.canonicalTestKey.isEmpty,
               let conflictId = try conn.queryInt64(
                   """
                   SELECT id FROM speaking_sessions
                   WHERE attempt_status = 'active' AND canonical_test_key = ? AND canonical_unit_key = ? LIMIT 1;
                   """, resolved.canonicalTestKey, resolved.canonicalUnitKey
               )
            {
                try conn.exec("UPDATE speaking_sessions SET attempt_status = 'archived' WHERE id = ?;", conflictId)
            }
            let insertSessSQL = """
            INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall,
                fc_score, lr_score, gra_score, p_score, review_json, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status)
            VALUES (?, ?, ?, 'recorded', NULL, NULL, NULL, NULL, NULL, '{}', ?, ?, ?, ?, ?, 'active');
            """
            try conn.exec(
                insertSessSQL, practicedDate, topicTitle, partScope, fp, trimmedUrl,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId
            )
            let sessionId = sqlite3_last_insert_rowid(conn.handle)
            _ = try upsertSpeakingCaptureTurnsUnlocked(
                sessionId: sessionId, existingTurns: [], questions: draft.questions, sessionIsGraded: false, on: conn
            )
            return sessionId
        }
    }

    @discardableResult
    public func saveRawSnapshot(_ draft: RawSnapshotDraft) throws -> Int64 {
        let sanitizedURL = ObsSanitizer.sanitizeURL(draft.sourceUrl)
        let incomingHash = CaptureCanonicalIdentity.fnv1a64Hex(draft.payloadJson)
        let incomingLen = draft.payloadJson.utf8.count
        func insertSnapshot(on conn: SQLiteConnection) throws -> Int64 {
            try inTransaction(on: conn) {
                // D11: Deduplicate raw_captures by (source_url, skill_hint, payload_hash)
                var existingId: Int64?
                let checkSQL = """
                SELECT id, payload_json FROM raw_captures
                WHERE source_url = ? AND skill_hint = ? AND status = ? AND OCTET_LENGTH(payload_json) = ?
                ORDER BY id DESC LIMIT 10;
                """
                let fallbackCheckSQL = """
                SELECT id, payload_json FROM raw_captures
                WHERE source_url = ? AND skill_hint = ? AND status = ?
                ORDER BY id DESC LIMIT 10;
                """
                do {
                    try conn.forEachRow(checkSQL, sanitizedURL, draft.skillHint, draft.status.rawValue, incomingLen) { r in
                        if existingId == nil, CaptureCanonicalIdentity.fnv1a64Hex(r.str(1)) == incomingHash {
                            existingId = r.i64(0)
                        }
                    }
                } catch {
                    try conn.forEachRow(fallbackCheckSQL, sanitizedURL, draft.skillHint, draft.status.rawValue) { r in
                        if existingId == nil, CaptureCanonicalIdentity.fnv1a64Hex(r.str(1)) == incomingHash {
                            existingId = r.i64(0)
                        }
                    }
                }
                if let existingId { return existingId }
                let sql = """
                    INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status)
                    VALUES (?, ?, ?, ?, ?);
                    """
                try conn.exec(
                    sql, sanitizedURL, draft.pageTitle, draft.skillHint,
                    draft.payloadJson, draft.status.rawValue
                )
                return sqlite3_last_insert_rowid(conn.handle)
            }
        }
        return draft.status == .pending
            ? try performWrite(invalidating: [.rawCaptures, .dashboard], insertSnapshot(on:))
            : try performObservabilityWrite(insertSnapshot(on:))
    }

    private static func isBusyOrLocked(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_BUSY || primary == SQLITE_LOCKED
    }

    private static func sleepForBusyRetry(attempt: Int) {
        let base = busyRetryBaseMicros << UInt32(min(max(0, attempt), 6))
        usleep(base + UInt32.random(in: 0...(base / 2)))
    }

    internal static func stepWithRetry(
        _ stmt: OpaquePointer, resetOnRetry: Bool = false, owner: DatabaseManager? = nil, sql: String = ""
    ) -> Int32 {
        var attempt = 0
        while true {
            let rc = sqlite3_step(stmt)
            if isBusyOrLocked(rc) && attempt < maxBusyRetries {
                owner?.recordBusyRetry(rc: rc, attempt: attempt + 1, context: sql)
                if resetOnRetry { sqlite3_reset(stmt) }
                sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            return rc
        }
    }

    internal func inTransaction<T>(on conn: SQLiteConnection, _ body: () throws -> T) throws -> T {
        let depth = conn.transactionDepth
        let startNs: UInt64 = depth == 0 ? RuntimePerfSampler.monotonicUptimeNanoseconds() : 0
        let sp = "sp_\(depth)"
        if depth == 0 { try conn.beginImmediate() } else { try executeRaw("SAVEPOINT \(sp);", on: conn) }
        conn.transactionDepth = depth + 1
        defer {
            conn.transactionDepth = depth
            if depth == 0 && isReadyForQueryTelemetry {
                let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                if endNs > startNs {
                    ObsQueryRuntimeTracker.shared.recordTransaction(
                        durationMs: Double(endNs - startNs) / 1_000_000.0,
                        label: "write_tx",
                        slowThresholdMs: Double(Self.slowQueryThresholdNs) / 1_000_000.0
                    )
                }
            }
        }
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
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        defer {
            let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            if endNs > startNs, (endNs - startNs) >= Self.slowQueryThresholdNs {
                recordSlowQuery(elapsedMs: Double(endNs - startNs) / 1_000_000.0, sql: sql)
            }
        }
        var attempt = 0
        while true {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(conn.handle, sql, nil, nil, &errMsg)
            if rc == SQLITE_OK { return }
            let extCode = conn.lastExtendedErrorCode() != 0 ? conn.lastExtendedErrorCode() : rc
            let message = errMsg.map { String(cString: $0) } ?? conn.lastErrorMessage()
            if let errMsg { sqlite3_free(errMsg) }
            if Self.isBusyOrLocked(rc) && attempt < Self.maxBusyRetries {
                recordBusyRetry(rc: rc, attempt: attempt + 1, context: sql)
                Self.sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            throw DatabaseError.executionFailed(sql: sql, message: message, extendedCode: extCode)
        }
    }

    private static func columnsHaveEqualBytes(_ stmt: OpaquePointer, lhs: Int32, rhs: Int32) -> Bool {
        guard let p1 = sqlite3_column_text(stmt, lhs), let p2 = sqlite3_column_text(stmt, rhs) else { return false }
        let n1 = Int(sqlite3_column_bytes(stmt, lhs))
        return n1 == Int(sqlite3_column_bytes(stmt, rhs)) && (n1 == 0 || memcmp(p1, p2, n1) == 0)
    }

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
            var trimmedStr = rawStr
            if ptr[0] == 0x20 || ptr[n - 1] == 0x20 {
                hasUntrimmedEntry = true
                var s = 0
                var e = n
                while s < e && ptr[s] == 0x20 { s += 1 }
                while e > s && ptr[e - 1] == 0x20 { e -= 1 }
                trimmedStr = s < e ? String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: s), count: e - s), as: UTF8.self) : ""
            }
            let newId = entries.count
            entries.append((rawStr, trimmedStr, byteArena.count, n))
            byteArena.append(contentsOf: rawBuf)
            table[slot] = newId
            return (rawStr, newId, true)
        }
    }

    fileprivate static func logWarning(_ message: String) {
        ObsLog.database.warning("\(ObsSanitizer.sanitizeText(message), privacy: .public)")
    }

    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY, value TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS writing_submissions (
        id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL,
        task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
        test_name TEXT DEFAULT '', prompt_text TEXT NOT NULL,
        image_paths_json TEXT NOT NULL DEFAULT '[]', essay_text TEXT NOT NULL,
        word_count INTEGER NOT NULL, duration_sec INTEGER DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
        band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
        review_json TEXT NOT NULL DEFAULT '{}',
        capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT '',
        canonical_test_key TEXT NOT NULL DEFAULT '', canonical_unit_key TEXT NOT NULL DEFAULT '',
        source_entity_id TEXT NOT NULL DEFAULT '',
        attempt_status TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    );
    CREATE TABLE IF NOT EXISTS speaking_sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL, part_scope TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
        band_overall REAL, fc_score REAL, lr_score REAL, gra_score REAL, p_score REAL,
        review_json TEXT NOT NULL DEFAULT '{}',
        capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT '',
        canonical_test_key TEXT NOT NULL DEFAULT '', canonical_unit_key TEXT NOT NULL DEFAULT '',
        source_entity_id TEXT NOT NULL DEFAULT '',
        attempt_status TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    );
    CREATE TABLE IF NOT EXISTS practice_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date TEXT NOT NULL, skill TEXT NOT NULL CHECK (skill IN ('listening','reading')),
        test_name TEXT NOT NULL, raw_score INTEGER, band_score REAL,
        capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT '',
        canonical_test_key TEXT NOT NULL DEFAULT '', canonical_unit_key TEXT NOT NULL DEFAULT '',
        source_entity_id TEXT NOT NULL DEFAULT '',
        attempt_status TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    );
    CREATE TABLE IF NOT EXISTS question_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        q_num INTEGER NOT NULL, part INTEGER NOT NULL, question_type TEXT DEFAULT '', question_text TEXT DEFAULT '',
        user_answer TEXT DEFAULT '', correct_answer TEXT NOT NULL,
        is_correct INTEGER NOT NULL, is_guessed INTEGER NOT NULL DEFAULT 0,
        auto_error_type TEXT DEFAULT '', agy_error_type TEXT DEFAULT '', agy_diagnosis TEXT DEFAULT '',
        group_index INTEGER, options_json TEXT NOT NULL DEFAULT '[]',
        official_explanation TEXT NOT NULL DEFAULT '', evidence_anchor_json TEXT NOT NULL DEFAULT '{}'
    );
    CREATE TABLE IF NOT EXISTS raw_captures (
        id INTEGER PRIMARY KEY AUTOINCREMENT, source_url TEXT NOT NULL, page_title TEXT DEFAULT '',
        skill_hint TEXT DEFAULT '', payload_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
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
        user_transcript TEXT NOT NULL DEFAULT '', analysis_json TEXT NOT NULL DEFAULT '{}',
        model_answer_text TEXT NOT NULL DEFAULT '', model_answer_audio_local_path TEXT NOT NULL DEFAULT '',
        model_answer_audio_duration_sec REAL
    );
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
    CREATE TABLE IF NOT EXISTS practice_materials (
        id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        part INTEGER NOT NULL CHECK (part BETWEEN 1 AND 4), title TEXT NOT NULL DEFAULT '',
        content_blocks_json TEXT NOT NULL DEFAULT '[]', question_groups_json TEXT NOT NULL DEFAULT '[]',
        audio_url TEXT NOT NULL DEFAULT '', audio_local_path TEXT NOT NULL DEFAULT '',
        UNIQUE(log_id, part)
    );
    CREATE TABLE IF NOT EXISTS review_drills (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
        log_id INTEGER REFERENCES practice_logs(id) ON DELETE CASCADE,
        question_item_id INTEGER REFERENCES question_items(id) ON DELETE CASCADE,
        writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE CASCADE,
        speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE CASCADE,
        speaking_turn_id INTEGER REFERENCES speaking_turns(id) ON DELETE CASCADE,
        sort_order INTEGER NOT NULL DEFAULT 0,
        payload_json TEXT NOT NULL DEFAULT '{}',
        explanation TEXT NOT NULL DEFAULT '',
        review_status TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending','submitted','passed','retry')),
        user_audio_local_path TEXT NOT NULL DEFAULT '',
        user_audio_duration_sec REAL,
        user_transcript TEXT NOT NULL DEFAULT '',
        agy_feedback TEXT NOT NULL DEFAULT '',
        CHECK (
            (skill IN ('listening','reading')
                AND log_id IS NOT NULL AND writing_submission_id IS NULL
                AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
            OR (skill = 'writing'
                AND writing_submission_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
                AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
            OR (skill = 'speaking'
                AND speaking_session_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
                AND writing_submission_id IS NULL)
        )
    );
    CREATE TABLE IF NOT EXISTS obs_sessions (
        session_id TEXT PRIMARY KEY, started_at TEXT NOT NULL, ended_at TEXT,
        app_version TEXT, build_version TEXT, git_sha TEXT,
        os_version TEXT, schema_version TEXT
    );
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
        parse_ms REAL NOT NULL DEFAULT 0, media_ms REAL NOT NULL DEFAULT 0,
        db_ms REAL NOT NULL DEFAULT 0, payload_bytes INTEGER NOT NULL DEFAULT 0,
        error_code TEXT, error_detail TEXT, raw_capture_id INTEGER, quality_json TEXT,
        anomalies_json TEXT, richness_before INTEGER, richness_after INTEGER, meta_json TEXT,
        saved_log_id INTEGER, target_table TEXT, attempt_group_id TEXT, parse_source TEXT
    );
    CREATE TABLE IF NOT EXISTS obs_perf_samples (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        sample_kind TEXT NOT NULL, metric_name TEXT NOT NULL, value REAL NOT NULL, unit TEXT NOT NULL, meta_json TEXT
    );
    """

    private static let schemaIndexesSQL = """
    CREATE INDEX IF NOT EXISTS idx_logs_skill_date ON practice_logs(skill, practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_logs_date_id ON practice_logs(practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_logs_capture_fingerprint ON practice_logs(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_logs_status_skill_date ON practice_logs(attempt_status, skill, practiced_date DESC, id DESC);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_logs_active_canonical ON practice_logs(skill, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active';
    CREATE INDEX IF NOT EXISTS idx_writing_capture_fingerprint ON writing_submissions(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_writing_date_id ON writing_submissions(practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_writing_status_task ON writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score);
    CREATE INDEX IF NOT EXISTS idx_writing_status_active_date ON writing_submissions(attempt_status, practiced_date DESC, id DESC);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_writing_active_canonical ON writing_submissions(task_type, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active';
    CREATE INDEX IF NOT EXISTS idx_speaking_date_id ON speaking_sessions(practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_speaking_capture_fingerprint ON speaking_sessions(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_speaking_status_date_id ON speaking_sessions(status, practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_speaking_status_active_date ON speaking_sessions(attempt_status, practiced_date DESC, id DESC);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_speaking_active_canonical ON speaking_sessions(canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active';
    CREATE INDEX IF NOT EXISTS idx_sturns_session ON speaking_turns(session_id, part, turn_order);
    CREATE INDEX IF NOT EXISTS idx_sturns_session_qkey ON speaking_turns(session_id, source_question_key) WHERE source_question_key != '';
    CREATE UNIQUE INDEX IF NOT EXISTS idx_sturns_session_qkey_uniq ON speaking_turns(session_id, LOWER(source_question_key)) WHERE source_question_key != '';
    CREATE UNIQUE INDEX IF NOT EXISTS idx_question_items_log_qnum ON question_items(log_id, q_num);
    CREATE INDEX IF NOT EXISTS idx_qitems_log_part_qnum ON question_items(log_id, part, q_num, is_correct);
    CREATE INDEX IF NOT EXISTS idx_qitems_wrong_or_guessed_cover ON question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type, (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)) WHERE is_correct = 0 OR is_guessed = 1;
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_priority_date ON study_clips(is_mastered, priority DESC, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_skill_source ON study_clips(skill, source_test);
    CREATE INDEX IF NOT EXISTS idx_raw_captures_status_created ON raw_captures(status, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_ts ON obs_ui_events(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_session_ts ON obs_ui_events(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_type_ts ON obs_ui_events(event_type, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_log_part ON obs_audio_play_spans(log_id, part_index);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_ts ON obs_audio_play_spans(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_session ON obs_audio_play_spans(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_ts ON obs_capture_runs(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_outcome_ts ON obs_capture_runs(outcome, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_fingerprint ON obs_capture_runs(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_raw_capture ON obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_session ON obs_capture_runs(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_group ON obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_kind_metric_ts ON obs_perf_samples(sample_kind, metric_name, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_ts ON obs_perf_samples(ts);
    CREATE INDEX IF NOT EXISTS idx_review_drills_log ON review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_writing ON review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_speaking ON review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_qitem ON review_drills(question_item_id) WHERE question_item_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_sturn ON review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL;
    """
}

internal protocol SQLiteBindable { func bindSQLite(to stmt: OpaquePointer, index: inout Int32) }
@inline(__always)
private func finishBind(_ rc: Int32, _ kind: StaticString, _ index: inout Int32) {
    if rc != SQLITE_OK { DatabaseManager.logWarning("sqlite3_bind_\(kind) failed (rc=\(rc)) at parameter index \(index).") }
    index += 1
}
extension String: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let rc: Int32
        if isEmpty { rc = sqlite3_bind_text(stmt, index, "", 0, nil) }
        else {
            var mutable = self
            rc = mutable.withUTF8 { buf in
                guard let base = buf.baseAddress else { return sqlite3_bind_text(stmt, index, "", 0, transient) }
                return base.withMemoryRebound(to: CChar.self, capacity: buf.count) { sqlite3_bind_text(stmt, index, $0, Int32(buf.count), transient) }
            }
        }
        finishBind(rc, "text", &index)
    }
}
extension Int64: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) { finishBind(sqlite3_bind_int64(stmt, index, self), "int64", &index) }
}
extension Int: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) { finishBind(sqlite3_bind_int64(stmt, index, Int64(self)), "int64(Int)", &index) }
}
extension Double: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) {
        finishBind(isFinite ? sqlite3_bind_double(stmt, index, self) : sqlite3_bind_null(stmt, index), "double", &index)
    }
}
extension Bool: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) { finishBind(sqlite3_bind_int64(stmt, index, self ? 1 : 0), "int64(Bool)", &index) }
}
extension Optional: SQLiteBindable where Wrapped: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) {
        if let v = self { v.bindSQLite(to: stmt, index: &index) } else { finishBind(sqlite3_bind_null(stmt, index), "null", &index) }
    }
}
extension Array: SQLiteBindable where Element: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) {
        for element in self { element.bindSQLite(to: stmt, index: &index) }
    }
}

internal struct SQLiteSkipNil<Wrapped: SQLiteBindable>: SQLiteBindable {
    let value: Wrapped?
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: inout Int32) {
        value?.bindSQLite(to: stmt, index: &index)
    }
}

@inline(__always)
internal func optBind<T: SQLiteBindable>(_ value: T?) -> SQLiteSkipNil<T> { SQLiteSkipNil(value: value) }

@inline(__always)
internal func bindParams<each T: SQLiteBindable>(_ stmt: OpaquePointer, _ values: repeat each T) {
    var idx: Int32 = 1
    repeat (each values).bindSQLite(to: stmt, index: &idx)
}

internal struct SQLiteRow {
    let stmt: OpaquePointer
    @inline(__always) private func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    @inline(__always) func i64(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    @inline(__always) func i(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
    @inline(__always) func bool(_ i: Int32) -> Bool { sqlite3_column_int64(stmt, i) != 0 }
    @inline(__always) func dbl(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    @inline(__always) func optInt(_ col: Int32) -> Int? { isNull(col) ? nil : i(col) }
    @inline(__always) func optI64(_ i: Int32) -> Int64? { isNull(i) ? nil : i64(i) }
    @inline(__always) func optDbl(_ i: Int32) -> Double? { isNull(i) ? nil : dbl(i) }
    @inline(__always) func str(_ i: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, i), case let n = Int(sqlite3_column_bytes(stmt, i)), n > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self)
    }
    @inline(__always) func optStr(_ i: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, i) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, i))
        return n > 0 ? String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self) : ""
    }
    @inline(__always) func jsonObj(_ i: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, i) else { return "{}" }
        let n = Int(sqlite3_column_bytes(stmt, i))
        if n == 0 || (n == 2 && ptr[0] == 0x7B && ptr[1] == 0x7D) { return "{}" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self)
    }
    @inline(__always) func skill(_ i: Int32) -> Skill? {
        guard let ptr = sqlite3_column_text(stmt, i) else { return nil }
        switch (Int(sqlite3_column_bytes(stmt, i)), ptr[0]) {
        case (7, 0x72): return memcmp(ptr, "reading", 7) == 0 ? .reading : nil
        case (7, 0x77): return memcmp(ptr, "writing", 7) == 0 ? .writing : nil
        case (8, 0x73): return memcmp(ptr, "speaking", 8) == 0 ? .speaking : nil
        case (9, 0x6C): return memcmp(ptr, "listening", 9) == 0 ? .listening : nil
        default: return nil
        }
    }
}
