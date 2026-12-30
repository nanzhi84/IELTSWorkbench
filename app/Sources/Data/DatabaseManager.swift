import Darwin
import Foundation
import os
import SQLite3

public enum DatabaseError: Error, LocalizedError, Sendable {
    case openFailed(path: String, message: String, extendedCode: Int32 = 0)
    case prepareFailed(sql: String, message: String, extendedCode: Int32 = 0)
    case executionFailed(sql: String, message: String, extendedCode: Int32 = 0)
    case invalidData(String), readOnlyDatabase
    case unsupportedFutureSchema(found: Int64, supported: Int64)
    case unsupportedLegacySchema(found: Int64, minimum: Int64)
    case backupFailed(path: String, message: String)

    public var sqliteExtendedCode: Int32? {
        switch self {
        case .openFailed(_, _, let code), .prepareFailed(_, _, let code), .executionFailed(_, _, let code): return code != 0 ? code : nil
        case .invalidData, .readOnlyDatabase, .unsupportedFutureSchema, .unsupportedLegacySchema, .backupFailed: return nil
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
        case .unsupportedFutureSchema(let found, let supported):
            return "Database schema version user_version=\(found) is newer than supported version \(supported). Please update IELTSWorkbench before opening this database."
        case .unsupportedLegacySchema(let found, let minimum):
            return "Database schema version user_version=\(found) is older than minimum supported version \(minimum). Restore or upgrade from a v12+ backup."
        case .backupFailed(let p, let m): return "Database backup failed at \(p): \(m)"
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
        private(set) var isClosed = false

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

    internal struct CacheDomain: OptionSet {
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

    internal struct DomainSlots<T: Sendable>: Sendable {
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

    internal struct DomainEpochs: Equatable, Sendable {
        private var slots = DomainSlots<UInt64>(repeating: 1)
        @inline(__always) static func == (lhs: Self, rhs: Self) -> Bool { lhs.slots.elementsEqual(rhs.slots, for: .all) }
        @inline(__always) mutating func bump(_ domains: CacheDomain) { slots.mutate(domains) { $0 &+= 1 } }
        @inline(__always) func matches(_ other: Self, for domains: CacheDomain) -> Bool { slots.elementsEqual(other.slots, for: domains) }
    }

    internal struct DomainInFlight {
        private var slots = DomainSlots<Int>(repeating: 0)
        @inline(__always) mutating func adjust(_ domains: CacheDomain, by delta: Int) { slots.mutate(domains) { $0 = max(0, $0 + delta) } }
        @inline(__always) func hasAny(in domains: CacheDomain) -> Bool { !slots.allSatisfy(domains) { $0 <= 0 } }
    }

    internal struct StudyClipsNavKey: Hashable {
        let mastered: ClipMasteredFilter, filter: ClipNavigationFilter, priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder
    }
    internal typealias QuestionGroupImageBackfillState = (remoteImageCount: Int, localImagePaths: [String], requiresVisualDiagram: Bool)
    internal typealias MaterialPartBackfillState = (hasBlocks: Bool, audioLocalPath: String, groupImages: [QuestionGroupImageBackfillState])
    internal typealias LogMaterialBackfillSummary = (expectedParts: Set<Int>, partsByNumber: [Int: MaterialPartBackfillState])
    internal typealias WritingClipLightEntry = (selectedText: String, createdAt: String, id: Int64)
    internal typealias WritingClipSourceBucket = (sourceTest: String, entries: [WritingClipLightEntry])
    internal struct WritingClipMatchCacheKey: Hashable {
        let taskType: WritingTaskType, testName: String, promptText: String
    }
    internal struct ClippedTextsCacheKey: Hashable {
        let skill: Skill
        let sourceTests: [String]
    }
    internal struct ConsolidationSummaryCacheKey: Hashable {
        let filter: ClipNavigationFilter
        let nowDay: Int
    }
    internal struct CaptureRichnessCacheKey: Hashable {
        let fingerprint: String
        let scope: String
    }
    internal typealias CachedCaptureRichnessEntry = (value: PersistedCaptureRichness?, dbAttachmentEpoch: UInt64, storeMutationEpoch: UInt64)

    internal struct ReadCache {
        static let maxKeyedEntries = 64, maxHeavyClipEntries = 12, maxReviewLogEntries = 24, maxDashboardEntries = 4
        var settings: [String: String]?, dashboardDiagnostics: DashboardDiagnostics?, officialBandRecords: [OfficialBandRecord]?
        var dashboardSnapshots: [Int: DashboardSnapshot] = [:], dashboardCoreSnapshots: [Int: DashboardSnapshot] = [:]
        var dashboardClipLoopSummaries: [Int: DashboardClipLoopSummary] = [:]
        var practiceLogs: [String: [PracticeLog]] = [:]
        var studyClipsNav: [StudyClipsNavKey: ClipListResult] = [:]
        var clipsForConsolidation: [ClipNavigationFilter: [StudyClip]] = [:], clipCounts: [ClipNavigationFilter: Int] = [:]
        var consolidationSummaries: [ConsolidationSummaryCacheKey: StudyClipConsolidationSummary] = [:]
        var studyClipById: [Int64: StudyClip] = [:], writingClipsBySource: [WritingClipSourceBucket]?
        var clippedTextsBySource: [ClippedTextsCacheKey: [String]] = [:]
        var writingClippedTexts: [WritingClipMatchCacheKey: [String]] = [:], persistedCaptureRichness: [CaptureRichnessCacheKey: CachedCaptureRichnessEntry] = [:]
        var questionItems: [Int64: [QuestionItem]] = [:], practiceMaterials: [Int64: [PracticeMaterial]] = [:]
        var materialBackfillSummary: [Int64: LogMaterialBackfillSummary]?
        var writingSubmissions: [WritingSubmission]?, writingSubmissionsAll: [WritingSubmission]?, writingSubmissionById: [Int64: WritingSubmission] = [:]
        var writingSubmissionSummaries: [WritingSubmissionSummary]?, writingSubmissionSummariesAll: [WritingSubmissionSummary]?
        var speakingSessions: [SpeakingSession]?, speakingSessionsAll: [SpeakingSession]?, speakingSessionById: [Int64: SpeakingSession] = [:], speakingTurns: [Int64: [SpeakingTurn]] = [:]
        var speakingSessionSummaries: [SpeakingSessionSummary]?, speakingSessionSummariesAll: [SpeakingSessionSummary]?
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
                dashboardClipLoopSummaries = [:]
                studyClipsNav = [:]; clipsForConsolidation = [:]; clipCounts = [:]
                consolidationSummaries = [:]
                studyClipById = [:]; writingClipsBySource = nil; writingClippedTexts = [:]
                clippedTextsBySource = [:]
            }
            if !domains.isDisjoint(with: .writingReadDomains) {
                writingSubmissions = nil; writingSubmissionsAll = nil; writingSubmissionById = [:]
                writingSubmissionSummaries = nil; writingSubmissionSummariesAll = nil
            }
            if !domains.isDisjoint(with: .captureRichnessReadDomains) { persistedCaptureRichness = [:] }
            if domains.contains(.speaking) {
                speakingSessions = nil; speakingSessionsAll = nil; speakingSessionById = [:]; speakingTurns = [:]
                speakingSessionSummaries = nil; speakingSessionSummariesAll = nil
            }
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

    internal final class UnsafeSendableBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    internal final class RawClipBuffer {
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

    internal struct CompactLogSkillTable {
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

    internal let writeQueue = DispatchQueue(label: "com.ieltsworkbench.sqlite.writer")
    internal static let asyncWorkQueue = DispatchQueue(
        label: "com.ieltsworkbench.sqlite.async.slices", qos: .userInitiated, attributes: .concurrent
    )
    internal static let boundedAsyncQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.ieltsworkbench.sqlite.async.bounded"
        q.maxConcurrentOperationCount = readPoolCapacity
        return q
    }()

    internal var writeConn: SQLiteConnection?
    internal var lastWriteConnDataVersion: Int64 = 0
    internal var hasWriteConnDataVersion: Bool = false
    internal let isInMemoryDatabase: Bool
    internal var isReadyForQueryTelemetry = false

    internal static let readPoolCapacity = 4
    internal let readSemaphore = DispatchSemaphore(value: DatabaseManager.readPoolCapacity)
    internal let readPoolLock = OSAllocatedUnfairLock<Void>()
    internal var idleReadConnections: [SQLiteConnection] = []
    internal var isReadPoolClosed: Bool = false
    private let closedStateLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    internal var isDatabaseClosed: Bool { closedStateLock.withLock { $0 } }

    internal struct ExternalFileStamp: Equatable {
        let walIno: ino_t
        let walSize: off_t
        let walMtimeSec: Int
        let walMtimeNsec: Int
    }

    // Lock hierarchy (strictly acyclic): writeQueue -> versionProbeLock -> cacheLock
    internal let versionProbeLock = NSLock()
    internal var versionCheckConn: SQLiteConnection?
    internal var walStatFd: Int32 = -1
    internal var cachedFileStamp: ExternalFileStamp?
    internal var lastObservedDataVersion: Int64? = nil

    internal let cacheLock = OSAllocatedUnfairLock<Void>()
    internal var externalChangeEpoch: Int64 = 0
    internal var readCache = ReadCache()
    internal var mutationEpoch: UInt64 = 1
    internal var observabilityWriteEpoch: UInt64 = 0
    internal var domainEpochs = DomainEpochs()
    internal var domainInFlight = DomainInFlight()
    internal var attachmentWriteEpoch: UInt64 = 0
    internal var inFlightWrites: Int = 0
    internal var inFlightObservabilityWrites: Int = 0
    internal var lastAllStudyClipCountHint: Int = 256

    internal struct DeepHealthEpochSnapshot: Equatable, Sendable {
        let mutationEpoch: UInt64
        let externalChangeEpoch: Int64
        let observabilityWriteEpoch: UInt64
    }

    internal struct CachedDeepDatabaseHealth: Sendable {
        let mutationEpoch: UInt64
        let externalChangeEpoch: Int64
        let observabilityWriteEpoch: UInt64
        let cachedAtUptimeNs: UInt64
        let quickCheckOK: Bool
        let quickCheckMessages: [String]
        let foreignKeyViolations: Int
        let tables: [DatabaseHealthTableStat]
        let rawCapturesByStatus: [String: Int]
    }
    internal static let deepHealthCacheTTLNs: UInt64 = 60_000_000_000
    internal var cachedDeepDatabaseHealth: CachedDeepDatabaseHealth?

    private struct RuntimeMetricsState {
        var busyRetryCountValue: Int64 = 0
        var slowQueryCountValue: Int64 = 0
        var maxQueryMsValue: Double = 0
        var attachedObservabilitySessionID: String?
        var slowQueryCallback: (@Sendable (_ elapsedMs: Double, _ sql: String) -> Void)?
        var busyRetryCallback: (@Sendable (_ rc: Int32, _ attempt: Int, _ context: String) -> Void)?
        var databaseErrorCallback: (@Sendable (_ code: String, _ message: String) -> Void)?
    }

    private let runtimeMetricsLock = OSAllocatedUnfairLock<RuntimeMetricsState>(initialState: RuntimeMetricsState())

    internal var attachedObservabilitySessionID: String? {
        runtimeMetricsLock.withLock { $0.attachedObservabilitySessionID }
    }

    public var onSlowQuery: (@Sendable (_ elapsedMs: Double, _ sql: String) -> Void)? {
        get { runtimeMetricsLock.withLock { $0.slowQueryCallback } }
        set { runtimeMetricsLock.withLock { $0.slowQueryCallback = newValue } }
    }

    public var onBusyRetry: (@Sendable (_ rc: Int32, _ attempt: Int, _ context: String) -> Void)? {
        get { runtimeMetricsLock.withLock { $0.busyRetryCallback } }
        set { runtimeMetricsLock.withLock { $0.busyRetryCallback = newValue } }
    }

    public var onDatabaseError: (@Sendable (_ code: String, _ message: String) -> Void)? {
        get { runtimeMetricsLock.withLock { $0.databaseErrorCallback } }
        set { runtimeMetricsLock.withLock { $0.databaseErrorCallback = newValue } }
    }

    internal static let currentSchemaVersionString = "15.0"
    internal static let currentUserVersion: Int64 = 1500
    internal static let minimumSupportedUserVersion: Int64 = 1200
    internal static let maxBusyRetries = 6
    internal static let busyRetryBaseMicros: UInt32 = 2_000
    internal static let slowQueryThresholdNs: UInt64 = 100_000_000

    internal static let readSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;
    PRAGMA cache_size = -16000; PRAGMA mmap_size = 67108864;
    """
    internal static let versionProbePragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA cache_size = 16; PRAGMA mmap_size = 0;
    """
    internal static let writeSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
    PRAGMA temp_store = MEMORY; PRAGMA cache_size = -16000; PRAGMA mmap_size = 67108864;
    """
    internal static let journalModeWALPragmaSQL = "PRAGMA journal_mode = WAL;"
    internal static let autoVacuumIncrementalPragmaSQL = "PRAGMA auto_vacuum = INCREMENTAL;"

    public var currentMutationEpoch: UInt64 { cacheLock.withLock { mutationEpoch } }
    public var currentAttachmentWriteEpoch: UInt64 { cacheLock.withLock { attachmentWriteEpoch } }

    public func runtimeMetrics() -> DatabaseRuntimeMetrics {
        runtimeMetricsLock.withLock { state in
            DatabaseRuntimeMetrics(
                busy_retry_count: state.busyRetryCountValue,
                slow_query_count: state.slowQueryCountValue,
                max_query_ms: (state.maxQueryMsValue * 1000.0).rounded() / 1000.0
            )
        }
    }

    public func attachObservabilityRecorder(_ recorder: ObservabilityRecorder?) {
        guard let recorder else {
            runtimeMetricsLock.withLock { $0.attachedObservabilitySessionID = nil }
            onSlowQuery = nil
            onBusyRetry = nil
            onDatabaseError = nil
            return
        }
        runtimeMetricsLock.withLock { $0.attachedObservabilitySessionID = recorder.sessionId }
        onSlowQuery = { [weak recorder] elapsedMs, sql in
            recorder?.recordSlowQuerySample(operation: Self.abbreviatedSQL(sql), durationMs: elapsedMs)
        }
        onBusyRetry = { [weak recorder] rc, attempt, context in
            recorder?.recordBusyRetrySample(rc: rc, attempt: attempt, operation: Self.abbreviatedSQL(context))
        }
        onDatabaseError = { [weak recorder] code, message in
            recorder?.recordRecentError(source: "database", code: code, message: message)
        }
    }

    internal func notifyDatabaseErrorCallback(code: String, message: String) {
        let sanitized = ObsSanitizer.sanitizeText(message, maxLength: 256)
        let cb = runtimeMetricsLock.withLock { $0.databaseErrorCallback }
        cb?(code, sanitized)
    }

    internal func recordNonFatalDatabaseError(code: String, message: String) {
        let sanitized = ObsSanitizer.sanitizeText(message, maxLength: 256)
        ObsLog.database.error("\(sanitized, privacy: .public)")
        let cb = runtimeMetricsLock.withLock { $0.databaseErrorCallback }
        cb?(code, sanitized)
    }

    internal func recordNonFatalDatabaseError(code: String, context: String, error: Error) {
        let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
        let message = ObsSanitizer.sanitizeText("\(context): \(detail)", maxLength: 256)
        ObsLog.database.error("\(context, privacy: .public): \(detail, privacy: .public)")
        let cb = runtimeMetricsLock.withLock { $0.databaseErrorCallback }
        cb?(code, message)
    }

    internal func recordBusyRetry(rc: Int32, attempt: Int, context: String) {
        let cb: (@Sendable (Int32, Int, String) -> Void)? = runtimeMetricsLock.withLock { state in
            state.busyRetryCountValue += 1
            return state.busyRetryCallback
        }
        ObsLog.database.warning(
            "SQLite busy/locked retry #\(attempt) (rc=\(rc)) on \(Self.abbreviatedSQL(context), privacy: .public)"
        )
        cb?(rc, attempt, context)
    }

    internal func recordSlowQuery(elapsedMs: Double, sql: String) {
        let cb: (@Sendable (Double, String) -> Void)? = runtimeMetricsLock.withLock { state in
            state.slowQueryCountValue += 1
            if elapsedMs > state.maxQueryMsValue { state.maxQueryMsValue = elapsedMs }
            return state.slowQueryCallback
        }
        ObsLog.database.warning(
            "Slow SQLite query (\(String(format: "%.1f", elapsedMs), privacy: .public)ms): \(Self.abbreviatedSQL(sql), privacy: .public)"
        )
        cb?(elapsedMs, sql)
    }

    internal static func abbreviatedSQL(_ sql: String) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(sql)
        return collapsed.count > 160 ? String(collapsed.prefix(159)) + "…" : collapsed
    }

    internal func invalidateAllCacheLocked() {
        readCache.clearAll()
        cachedDeepDatabaseHealth = nil
        mutationEpoch &+= 1
        domainEpochs.bump(.all)
    }

    public func invalidateReadCache() { cacheLock.withLock { invalidateAllCacheLocked() } }

    public static func purgeSharedMemoryCaches() {
        LocalDictionaryFormatter.purgeMemoryCaches()
        WritingInlineDiffEngine.purgeMemoryCaches()
        DataDomainUtil.purgeMemoryCaches()
        ObjectiveSetAssembler.purgeMemoryCaches()
    }

    public func purgeMemoryCaches(includeStaticCaches: Bool = true) {
        cacheLock.withLock {
            readCache.clearAll()
            cachedDeepDatabaseHealth = nil
            domainEpochs.bump(.all)
        }
        readPoolLock.withLock {
            for conn in idleReadConnections { conn.close() }
            idleReadConnections.removeAll(keepingCapacity: false)
        }
        versionProbeLock.withLock {
            versionCheckConn?.clearStatementCache()
        }
        if !isReadOnly {
            writeQueue.sync {
                writeConn?.clearStatementCache()
            }
        }
        if includeStaticCaches {
            Self.purgeSharedMemoryCaches()
        }
    }

    public func upsertStudyClip(_ draft: SelectionClipDraft) throws -> ClipUpsertResult {
        try upsertStudyClip(
            selectedText: draft.selectedText, contextSentence: draft.contextSentence,
            highlightStart: draft.highlightStart, highlightEnd: draft.highlightEnd,
            note: draft.note, meaning: draft.meaning,
            skill: draft.skill, sourceTest: draft.sourceTest, sourceURL: draft.sourceURL
        )
    }

    private static func existingDirectoryURL(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return url
    }

    private static func repoLocalDataDirectory(currentDirectoryPath: String, bundleURL: URL) -> URL? {
        func dataDir(in parent: URL) -> URL? { existingDirectoryURL(at: parent.appending(component: "data", directoryHint: .isDirectory)) }
        if !currentDirectoryPath.isEmpty {
            let cwd = URL(filePath: currentDirectoryPath, directoryHint: .isDirectory).standardizedFileURL
            if let hit = dataDir(in: cwd) { return hit }
            if FileManager.default.fileExists(atPath: cwd.appending(component: "Package.swift", directoryHint: .notDirectory).path(percentEncoded: false)),
               let hit = dataDir(in: cwd.deletingLastPathComponent()) { return hit }
        }
        if bundleURL.pathExtension.lowercased() == "app" {
            let std = bundleURL.standardizedFileURL
            let sym = bundleURL.resolvingSymlinksInPath().standardizedFileURL
            for base in (sym.path(percentEncoded: false) == std.path(percentEncoded: false) ? [std] : [std, sym]) {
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
            URL(filePath: home, directoryHint: .isDirectory).standardizedFileURL
                .appending(component: "Library", directoryHint: .isDirectory)
                .appending(component: "Application Support", directoryHint: .isDirectory)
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
            return localDataDir.appending(component: "ielts.db", directoryHint: .notDirectory).path(percentEncoded: false)
        }
        let appSupportDir = defaultApplicationSupportDirectory(
            environment: environment,
            applicationSupportDirectory: applicationSupportDirectory
        )
        return appSupportDir
            .appending(component: "IELTSWorkbench", directoryHint: .isDirectory)
            .appending(component: "ielts.db", directoryHint: .notDirectory)
            .path(percentEncoded: false)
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

    public func close() {
        writeQueue.sync {
            closeUnlocked()
        }
    }

    private func closeUnlocked() {
        closedStateLock.withLock { $0 = true }
        readPoolLock.withLock {
            isReadPoolClosed = true
            for conn in idleReadConnections { conn.close() }
            idleReadConnections.removeAll(keepingCapacity: false)
        }
        versionProbeLock.withLock {
            versionCheckConn?.close()
            versionCheckConn = nil
            if walStatFd >= 0 {
                Darwin.close(walStatFd)
                walStatFd = -1
            }
            cachedFileStamp = nil
        }
        cacheLock.withLock {
            readCache.clearAll()
        }
        writeConn?.close()
        writeConn = nil
    }

    deinit {
        closeUnlocked()
    }

    internal static func logWarning(_ message: String) {
        ObsLog.database.warning("\(ObsSanitizer.sanitizeText(message), privacy: .public)")
    }

    internal static let schemaSQL = """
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
        event_type TEXT NOT NULL, entity_type TEXT, entity_id TEXT, duration_ms INTEGER, meta_json TEXT,
        source TEXT NOT NULL DEFAULT 'native', surface TEXT NOT NULL DEFAULT '',
        control_id TEXT NOT NULL DEFAULT '', trace_id TEXT
    );
    CREATE TABLE IF NOT EXISTS obs_input_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        source TEXT NOT NULL DEFAULT 'native', surface TEXT NOT NULL DEFAULT '',
        field_name TEXT NOT NULL DEFAULT '', action TEXT NOT NULL DEFAULT 'submit',
        entity_type TEXT NOT NULL DEFAULT '', entity_id TEXT NOT NULL DEFAULT '',
        trigger TEXT NOT NULL DEFAULT '', content_text TEXT NOT NULL DEFAULT '',
        previous_text TEXT, content_hash TEXT NOT NULL DEFAULT '',
        outcome TEXT NOT NULL DEFAULT '', meta_json TEXT
    );
    CREATE TABLE IF NOT EXISTS obs_audio_play_spans (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        log_id INTEGER NOT NULL, part_index INTEGER NOT NULL, start_sec REAL NOT NULL, end_sec REAL NOT NULL,
        playback_rate REAL NOT NULL DEFAULT 1.0, trigger TEXT NOT NULL,
        skill TEXT NOT NULL DEFAULT 'listening', entity_type TEXT NOT NULL DEFAULT 'practice_log',
        entity_id INTEGER NOT NULL DEFAULT 0, speaking_turn_id INTEGER, review_drill_id INTEGER,
        bar_surface TEXT NOT NULL DEFAULT '', track_kind TEXT NOT NULL DEFAULT '',
        audio_take_id INTEGER, audio_local_path TEXT NOT NULL DEFAULT '',
        play_session_id TEXT NOT NULL DEFAULT '', track_duration_sec REAL,
        wall_listened_ms INTEGER, end_reason TEXT NOT NULL DEFAULT '', coverage_ratio REAL,
        coord_space TEXT NOT NULL DEFAULT 'absolute'
    );
    CREATE TABLE IF NOT EXISTS obs_audio_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        play_session_id TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT 'native',
        skill TEXT NOT NULL DEFAULT '', bar_surface TEXT NOT NULL DEFAULT '',
        entity_type TEXT NOT NULL DEFAULT '', entity_id INTEGER NOT NULL DEFAULT 0,
        speaking_turn_id INTEGER, review_drill_id INTEGER,
        track_kind TEXT NOT NULL DEFAULT '', audio_take_id INTEGER,
        audio_local_path TEXT NOT NULL DEFAULT '', action TEXT NOT NULL,
        from_sec REAL, to_sec REAL, delta_sec REAL, track_duration_sec REAL,
        from_rate REAL, to_rate REAL, was_playing INTEGER,
        trigger TEXT NOT NULL DEFAULT '', end_reason TEXT NOT NULL DEFAULT '', meta_json TEXT
    );
    CREATE TABLE IF NOT EXISTS speaking_audio_takes (
        id INTEGER PRIMARY KEY AUTOINCREMENT, created_at TEXT NOT NULL,
        obs_session_id TEXT NOT NULL DEFAULT '', speaking_session_id INTEGER NOT NULL,
        speaking_turn_id INTEGER NOT NULL, review_drill_id INTEGER,
        source_kind TEXT NOT NULL, take_index INTEGER NOT NULL DEFAULT 1,
        run_id TEXT NOT NULL DEFAULT '', is_active INTEGER NOT NULL DEFAULT 1,
        superseded_by_take_id INTEGER, audio_local_path TEXT NOT NULL,
        audio_url TEXT NOT NULL DEFAULT '', audio_sha256 TEXT NOT NULL DEFAULT '',
        audio_bytes INTEGER, duration_sec REAL, sample_rate INTEGER, channel_count INTEGER,
        transcript TEXT NOT NULL DEFAULT '', agy_feedback TEXT NOT NULL DEFAULT '',
        review_status TEXT NOT NULL DEFAULT ''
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

    internal static let schemaIndexesSQL = """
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
    CREATE UNIQUE INDEX IF NOT EXISTS idx_sturns_session_qkey_uniq ON speaking_turns(session_id, LOWER(source_question_key)) WHERE source_question_key != '';
    CREATE INDEX IF NOT EXISTS idx_sturns_closed_loop_cover ON speaking_turns(session_id, part, (CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END));
    CREATE UNIQUE INDEX IF NOT EXISTS idx_question_items_log_qnum ON question_items(log_id, q_num);
    CREATE INDEX IF NOT EXISTS idx_qitems_log_part_qnum ON question_items(log_id, part, q_num, is_correct);
    CREATE INDEX IF NOT EXISTS idx_qitems_wrong_or_guessed_cover ON question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type, (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)) WHERE is_correct = 0 OR is_guessed = 1;
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_priority_date ON study_clips(is_mastered, priority DESC, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_skill_source_date ON study_clips(is_mastered, skill, source_test, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_skill_source_date ON study_clips(skill, source_test, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_clips_skill_source_loop_cover ON study_clips(skill, source_test, is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at);
    CREATE INDEX IF NOT EXISTS idx_clips_loop_summary_cover ON study_clips(is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at);
    CREATE INDEX IF NOT EXISTS idx_clips_norm_text_ctx ON study_clips(LOWER(TRIM(selected_text)), LOWER(TRIM(context_sentence)));
    CREATE INDEX IF NOT EXISTS idx_clips_writing_norm_text ON study_clips(LOWER(TRIM(selected_text)), source_test) WHERE skill = 'writing' AND source_test != '';
    CREATE INDEX IF NOT EXISTS idx_raw_captures_status_created ON raw_captures(status, created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_raw_captures_parsed_unpruned ON raw_captures(status, created_at DESC, id DESC) WHERE status = 'parsed' AND payload_json != '{"pruned":true}';
    CREATE INDEX IF NOT EXISTS idx_obs_sessions_started ON obs_sessions(started_at DESC);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_ts ON obs_ui_events(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_session_ts ON obs_ui_events(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_type_ts ON obs_ui_events(event_type, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_trace_id ON obs_ui_events(trace_id) WHERE trace_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_surface_ts ON obs_ui_events(surface, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_input_events_ts ON obs_input_events(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_input_events_session_ts ON obs_input_events(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_input_events_entity_ts ON obs_input_events(entity_type, entity_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_input_events_surface_ts ON obs_input_events(surface, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_log_part ON obs_audio_play_spans(log_id, part_index);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_ts ON obs_audio_play_spans(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_session ON obs_audio_play_spans(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_skill_ts ON obs_audio_play_spans(skill, ts, log_id, part_index);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_events_ts ON obs_audio_events(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_events_session_ts ON obs_audio_events(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_events_entity_ts ON obs_audio_events(entity_type, entity_id, ts);
    CREATE INDEX IF NOT EXISTS idx_speaking_audio_takes_turn ON speaking_audio_takes(speaking_turn_id, take_index);
    CREATE INDEX IF NOT EXISTS idx_speaking_audio_takes_turn_active ON speaking_audio_takes(speaking_turn_id, source_kind, is_active, id DESC) WHERE review_drill_id IS NULL;
    CREATE INDEX IF NOT EXISTS idx_speaking_audio_takes_drill ON speaking_audio_takes(review_drill_id, take_index);
    CREATE INDEX IF NOT EXISTS idx_speaking_audio_takes_drill_active ON speaking_audio_takes(review_drill_id, source_kind, is_active, id DESC) WHERE review_drill_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_speaking_audio_takes_session ON speaking_audio_takes(speaking_session_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_ts ON obs_capture_runs(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_outcome_ts ON obs_capture_runs(outcome, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_fingerprint ON obs_capture_runs(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_raw_capture ON obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_session ON obs_capture_runs(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_group ON obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_trace_id ON obs_capture_runs(json_extract(meta_json, '$.trace_id'), ts, id) WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_kind_metric_ts ON obs_perf_samples(sample_kind, metric_name, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_ts ON obs_perf_samples(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_trace_id ON obs_perf_samples(json_extract(meta_json, '$.trace_id'), ts, id) WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_log ON review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_writing_cover ON review_drills(writing_submission_id, sort_order, id, review_status) WHERE writing_submission_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_speaking_cover ON review_drills(speaking_session_id, sort_order, id, review_status) WHERE speaking_session_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_qitem ON review_drills(question_item_id) WHERE question_item_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_sturn ON review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_review_drills_counts_cover ON review_drills(skill, log_id, writing_submission_id, speaking_session_id, review_status);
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
