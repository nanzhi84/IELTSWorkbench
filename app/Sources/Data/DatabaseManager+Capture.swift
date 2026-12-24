import Darwin
import Foundation
import SQLite3

extension DatabaseManager {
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
        let lookupSQL = """
        SELECT EXISTS(
            SELECT 1 FROM practice_logs WHERE capture_fingerprint IN (?1, ?2)
            UNION ALL SELECT 1 FROM practice_logs WHERE normalized_fingerprint != '' AND normalized_fingerprint = ?2
            UNION ALL SELECT 1 FROM writing_submissions WHERE capture_fingerprint IN (?1, ?2)
            UNION ALL SELECT 1 FROM writing_submissions WHERE normalized_fingerprint != '' AND normalized_fingerprint = ?2
            UNION ALL SELECT 1 FROM speaking_sessions WHERE capture_fingerprint IN (?1, ?2)
            UNION ALL SELECT 1 FROM speaking_sessions WHERE normalized_fingerprint != '' AND normalized_fingerprint = ?2
        );
        """
        return try performRead { conn in
            try conn.queryOne(lookupSQL, trimmed, norm) { $0.bool(0) } ?? false
        }
    }

    internal struct RichnessGroupMediaLite: Decodable {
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
        let norm = CaptureCanonicalIdentity.normalizeLookupFingerprint(trimmed)
        let scopePrefix = scopeColumn.map { "\($0) = ? AND " } ?? ""
        let preferredUnit = (preferredUnitKey?.isEmpty == false) ? preferredUnitKey : nil

        // Indexed lookup via normalized_fingerprint (idx_*_norm_fp covers (normalized_fingerprint, attempt_status, id DESC))
        if !norm.isEmpty {
            if let preferredUnit {
                let normSQL = """
                    SELECT id, capture_fingerprint, attempt_status, canonical_unit_key FROM \(table)
                    WHERE \(scopePrefix)normalized_fingerprint != '' AND normalized_fingerprint = ?
                    ORDER BY attempt_status ASC, id DESC;
                    """
                var bestPreferred: (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)?
                var bestFallback: (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)?
                try conn.forEachRow(normSQL, optBind(scopeValue), norm) { r in
                    let row = (id: r.i64(0), fingerprint: r.str(1), attemptStatus: AttemptStatus(rawValue: r.str(2)) ?? .active)
                    if bestFallback == nil { bestFallback = row }
                    if bestPreferred == nil && r.str(3) == preferredUnit { bestPreferred = row }
                }
                if let hit = bestPreferred ?? bestFallback { return hit }
            } else {
                let normSQL = """
                    SELECT id, capture_fingerprint, attempt_status FROM \(table)
                    WHERE \(scopePrefix)normalized_fingerprint != '' AND normalized_fingerprint = ?
                    ORDER BY attempt_status ASC, id DESC LIMIT 1;
                    """
                if let hit = try conn.queryOne(normSQL, optBind(scopeValue), norm, map: {
                    (id: $0.i64(0), fingerprint: $0.str(1), attemptStatus: AttemptStatus(rawValue: $0.str(2)) ?? .active)
                }) { return hit }
            }
        }

        // Exact fallback on capture_fingerprint index (zero temp B-tree; ranks any small match set in Swift)
        let exactSQL = """
            SELECT id, capture_fingerprint, attempt_status, canonical_unit_key FROM \(table)
            WHERE \(scopePrefix)capture_fingerprint IN (?, ?);
            """
        let altBind = norm.isEmpty ? trimmed : norm
        var best: (id: Int64, fingerprint: String, attemptStatus: AttemptStatus, matchesUnit: Bool)?
        try conn.forEachRow(exactSQL, optBind(scopeValue), trimmed, altBind) { r in
            let status = AttemptStatus(rawValue: r.str(2)) ?? .active
            let matchesUnit = preferredUnit != nil && r.str(3) == preferredUnit
            let cand = (id: r.i64(0), fingerprint: r.str(1), attemptStatus: status, matchesUnit: matchesUnit)
            guard let cur = best else { best = cand; return }
            if cand.matchesUnit != cur.matchesUnit {
                if cand.matchesUnit { best = cand }
            } else if (cand.attemptStatus == .active) != (cur.attemptStatus == .active) {
                if cand.attemptStatus == .active { best = cand }
            } else if cand.id > cur.id {
                best = cand
            }
        }
        return best.map { (id: $0.id, fingerprint: $0.fingerprint, attemptStatus: $0.attemptStatus) }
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

    private func findAuthoritativeObjectiveAliasUnlocked(
        skill: Skill, fingerprint: String, sourceUrl: String, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        guard let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: fingerprint, sourceUrl: sourceUrl, skill: skill
        ), !authKey.isEmpty else { return nil }
        let sql = """
            SELECT id, capture_fingerprint, attempt_status FROM practice_logs
            WHERE authoritative_record_key != '' AND authoritative_record_key = ? AND skill = ?
            ORDER BY attempt_status ASC, id ASC;
            """
        var candidates: [(id: Int64, fingerprint: String, attemptStatus: AttemptStatus)] = []
        try conn.forEachRow(sql, authKey, skill.rawValue) { r in
            candidates.append((r.i64(0), r.str(1), AttemptStatus(rawValue: r.str(2)) ?? .active))
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        let placeholders = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        var itemCounts: [Int64: Int] = [:]
        try conn.forEachRow(
            "SELECT log_id, COUNT(*) FROM question_items WHERE log_id IN (\(placeholders)) GROUP BY log_id;",
            candidates.map(\.id), cacheable: false
        ) { r in
            itemCounts[r.i64(0)] = r.i(1)
        }
        return candidates.min { a, b in
            let aActive = a.attemptStatus == .active, bActive = b.attemptStatus == .active
            if aActive != bActive { return aActive }
            let aCnt = itemCounts[a.id] ?? 0, bCnt = itemCounts[b.id] ?? 0
            if aCnt != bCnt { return aCnt > bCnt }
            return a.id < b.id
        }
    }

    private func findAuthoritativeWritingAliasUnlocked(
        for draft: CapturedWritingDraft, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        guard let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: .writing, taskType: draft.taskType
        ), !authKey.isEmpty else { return nil }
        let sql = """
            SELECT id, capture_fingerprint, attempt_status FROM writing_submissions
            WHERE authoritative_record_key != '' AND authoritative_record_key = ? AND task_type = ?
            ORDER BY attempt_status ASC, status ASC, id ASC LIMIT 1;
            """
        return try conn.queryOne(sql, authKey, draft.taskType.rawValue) {
            (id: $0.i64(0), fingerprint: $0.str(1), attemptStatus: AttemptStatus(rawValue: $0.str(2)) ?? .active)
        }
    }

    private func findAuthoritativeSpeakingAliasUnlocked(
        for draft: CapturedSpeakingDraft, on conn: SQLiteConnection
    ) throws -> (id: Int64, fingerprint: String, attemptStatus: AttemptStatus)? {
        guard let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: .speaking
        ), !authKey.isEmpty else { return nil }
        let sql = """
            SELECT id, capture_fingerprint, attempt_status FROM speaking_sessions
            WHERE authoritative_record_key != '' AND authoritative_record_key = ?
            ORDER BY attempt_status ASC, status ASC, id ASC LIMIT 1;
            """
        return try conn.queryOne(sql, authKey) {
            (id: $0.i64(0), fingerprint: $0.str(1), attemptStatus: AttemptStatus(rawValue: $0.str(2)) ?? .active)
        }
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
        var incomingMap: [Int: (user: String, correct: String)] = [:]
        incomingMap.reserveCapacity(draft.items.count)
        for item in draft.items where item.qNum > 0 {
            incomingMap[item.qNum] = (
                CaptureCanonicalIdentity.normalizeAnswerToken(item.userAnswer),
                CaptureCanonicalIdentity.normalizeAnswerToken(item.correctAnswer)
            )
        }
        guard !incomingMap.isEmpty else { return nil }
        var incomingNonEmptyUser = 0, incomingNonEmptyCorrect = 0
        for val in incomingMap.values {
            if !val.user.isEmpty { incomingNonEmptyUser += 1 }
            if !val.correct.isEmpty { incomingNonEmptyCorrect += 1 }
        }
        let incomingDigest = CaptureCanonicalIdentity.objectiveContentDigest(skill: draft.skill, normalizedItemsByQNum: incomingMap)
        let inAuthKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: draft.captureFingerprint, sourceUrl: draft.sourceUrl, skill: draft.skill
        )
        let authFilterSQL = inAuthKey != nil ? " AND (authoritative_record_key = '' OR authoritative_record_key = ?)" : ""

        // Phase 1: Indexed exact content_digest match (avoids loading question_items entirely)
        if incomingNonEmptyUser > 0 || (incomingMap.count >= 4 && incomingNonEmptyCorrect * 2 >= incomingMap.count) {
            let digestSQL = """
            SELECT id, test_name, capture_fingerprint FROM practice_logs
            WHERE attempt_status = 'active' AND skill = ? AND content_digest != '' AND content_digest = ?\(authFilterSQL);
            """
            var digestMatch: ObjectiveLogMatch?
            try conn.forEachRow(digestSQL, draft.skill.rawValue, incomingDigest, optBind(inAuthKey)) { r in
                let rowId = r.i64(0)
                if let existing = digestMatch, rowId <= existing.logId { return }
                if CaptureCanonicalIdentity.areObjectiveTitlesCompatible(
                    incoming: draft.testName, existing: r.str(1),
                    overlapCount: incomingMap.count, hasNonEmptyUserAnswer: incomingNonEmptyUser > 0,
                    isGenericName: Self.isGenericTestName, skill: draft.skill
                ) {
                    digestMatch = ObjectiveLogMatch(
                        logId: rowId, matchKind: .objectiveContentFallback, fingerprint: r.str(2), attemptStatus: .active
                    )
                }
            }
            if let digestMatch { return digestMatch }
        }

        // Phase 2: Partial-overlap fallback — exclude conflicting authoritative_record_key and canonical_test_key in SQL
        // and incompatible titles in Swift before loading any question_items
        let filterTestKey: String? = (!resolved.canonicalTestKey.isEmpty && !Self.isGenericTestName(draft.testName))
            ? resolved.canonicalTestKey : nil
        let testKeyFilterSQL = filterTestKey != nil ? " AND (canonical_test_key = '' OR canonical_test_key = ?)" : ""
        let candSQL = """
        SELECT id, test_name, capture_fingerprint, source_url FROM practice_logs
        WHERE attempt_status = 'active' AND skill = ?\(authFilterSQL)\(testKeyFilterSQL)
        ORDER BY id DESC;
        """
        var candidates: [(id: Int64, testName: String, fingerprint: String)] = []
        try conn.forEachRow(candSQL, draft.skill.rawValue, optBind(inAuthKey), optBind(filterTestKey)) { r in
            let rowFp = r.str(2), rowName = r.str(1)
            guard !Self.hasConflictingAuthoritativeKey(incomingKey: inAuthKey, rowFingerprint: rowFp, rowUrl: r.str(3), skill: draft.skill),
                  CaptureCanonicalIdentity.areObjectiveTitlesCompatible(
                      incoming: draft.testName, existing: rowName,
                      overlapCount: incomingMap.count, hasNonEmptyUserAnswer: incomingNonEmptyUser > 0,
                      isGenericName: Self.isGenericTestName, skill: draft.skill
                  )
            else { return }
            candidates.append((r.i64(0), rowName, rowFp))
        }
        guard !candidates.isEmpty else { return nil }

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

        candidates.sort { a, b in
            let aCnt = candItemsByLog[a.id]?.count ?? 0, bCnt = candItemsByLog[b.id]?.count ?? 0
            return aCnt != bCnt ? aCnt > bCnt : a.id > b.id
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
        let authFilterSQL = inAuthKey != nil ? " AND (authoritative_record_key = '' OR authoritative_record_key = ?)" : ""
        let testKeyBind: String? = resolved.canonicalTestKey.isEmpty ? nil : resolved.canonicalTestKey
        let testKeyFilterSQL = testKeyBind != nil ? " AND (canonical_test_key = '' OR canonical_test_key = ?)" : ""
        let entityBind: String? = (inQId?.isEmpty == false) ? inQId : nil
        let entityFilterSQL = entityBind != nil ? " AND (source_entity_id = '' OR source_entity_id = ?)" : ""
        let mockFilterSQL = resolved.isMock
            ? " AND (canonical_unit_key LIKE 'mock:%' OR canonical_unit_key = '')"
            : " AND canonical_unit_key NOT LIKE 'mock:%'"
        let sql = """
        SELECT id, test_name, prompt_text, essay_text, source_url, capture_fingerprint,
               source_entity_id, canonical_test_key, canonical_unit_key
        FROM writing_submissions
        WHERE attempt_status = 'active' AND task_type = ?\(authFilterSQL)\(testKeyFilterSQL)\(entityFilterSQL)\(mockFilterSQL)
        ORDER BY status ASC, id DESC;
        """
        var foundId: Int64?
        try conn.forEachRow(sql, draft.taskType.rawValue, optBind(inAuthKey), optBind(testKeyBind), optBind(entityBind)) { r in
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

        var audioMatchKeys = Set<String>()
        var localPaths = Set<String>()
        for t in targets {
            let urlKey = Self.canonicalSpeakingAudioMatchKey(t.audioUrl)
            if !urlKey.isEmpty { audioMatchKeys.insert(urlKey) }
            if !t.audioLocal.isEmpty {
                localPaths.insert(t.audioLocal)
            } else if !t.audioUrl.isEmpty,
                      let cached = attachmentStore.cachedRelativePath(forRemoteURL: t.audioUrl),
                      !cached.isEmpty
            {
                localPaths.insert(cached)
            }
        }
        guard !audioMatchKeys.isEmpty || !localPaths.isEmpty else { return nil }

        let sortedMatchKeys = audioMatchKeys.sorted()
        let sortedLocalPaths = localPaths.sorted()
        let selectCols = """
            SELECT t.id, t.session_id, s.status, s.capture_fingerprint, s.source_url,
                   t.part, t.source_question_key, t.user_audio_url, t.user_audio_local_path, s.source_entity_id
            FROM speaking_turns t JOIN speaking_sessions s ON s.id = t.session_id
            """
        var sqlBranches: [String] = []
        var bindValues: [String] = []
        if !sortedMatchKeys.isEmpty {
            let ph = Array(repeating: "?", count: sortedMatchKeys.count).joined(separator: ",")
            sqlBranches.append(
                "\(selectCols) WHERE s.attempt_status = 'active' AND t.user_audio_match_key != '' AND t.user_audio_match_key IN (\(ph))"
            )
            bindValues.append(contentsOf: sortedMatchKeys)
        }
        if !sortedLocalPaths.isEmpty {
            let ph = Array(repeating: "?", count: sortedLocalPaths.count).joined(separator: ",")
            sqlBranches.append(
                "\(selectCols) WHERE s.attempt_status = 'active' AND t.user_audio_local_path != '' AND t.user_audio_local_path IN (\(ph))"
            )
            bindValues.append(contentsOf: sortedLocalPaths)
        }
        let sql = sqlBranches.joined(separator: " UNION ") + ";"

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
        try conn.forEachRow(sql, bindValues, cacheable: false) { r in
            let sid = r.i64(1), sessFp = r.str(3).trimmed, sessUrl = r.str(4).trimmed
            let turnPart = r.i(5), turnKeyLower = r.str(6).trimmed.lowercased()
            let turnAudioUrl = r.str(7).trimmed, turnAudioLocal = r.str(8).trimmed
            let rowStoredEnt = DataDomainUtil.nonEmpty(r.str(9))?.lowercased()
            var acc = bySession[sid] ?? SessionAccum(sessionId: sid, isGraded: r.str(2).trimmed.lowercased() == "graded", fingerprint: sessFp)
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
        if bySession.count > 1 {
            let sids = Array(bySession.keys)
            let ph = Array(repeating: "?", count: sids.count).joined(separator: ",")
            try conn.forEachRow(
                """
                SELECT session_id, COUNT(*) FROM speaking_turns
                WHERE session_id IN (\(ph))
                  AND (TRIM(user_audio_url) != '' OR TRIM(user_audio_local_path) != '')
                GROUP BY session_id;
                """,
                sids, cacheable: false
            ) { r in
                bySession[r.i64(0)]?.totalRecordedTurns = r.i(1)
            }
        }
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
            let trimmedSourceUrl = draft.sourceUrl.trimmed
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: fp, sourceUrl: trimmedSourceUrl, skill: draft.skill
            ) ?? ""
            let contentDigest = preparedItems.isEmpty
                ? ""
                : CaptureCanonicalIdentity.objectiveContentDigest(skill: draft.skill, items: preparedItems)
            let logSQL = """
            INSERT INTO practice_logs (
                practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status,
                normalized_fingerprint, authoritative_record_key, content_digest
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?);
            """
            try conn.exec(
                logSQL, practicedDate, draft.skill.rawValue, draft.testName,
                effectiveRaw, persistedBand, fp, trimmedSourceUrl,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId,
                normFp, authKey, contentDigest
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

        let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(resolvedFp)
        let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
            fingerprint: resolvedFp, sourceUrl: resolvedUrl, skill: draft.skill
        ) ?? ""
        var mergedItems: [Int: (user: String, correct: String)] = [:]
        try conn.forEachRow("SELECT q_num, user_answer, correct_answer FROM question_items WHERE log_id = ?;", logId) { r in
            let qNum = r.i(0)
            guard qNum > 0 else { return }
            mergedItems[qNum] = (
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(1)),
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(2))
            )
        }
        let contentDigest = mergedItems.isEmpty
            ? ""
            : CaptureCanonicalIdentity.objectiveContentDigest(skill: draft.skill, normalizedItemsByQNum: mergedItems)

        let updateLogSQL = """
        UPDATE practice_logs SET test_name = ?, raw_score = ?, band_score = ?, source_url = ?, capture_fingerprint = ?,
            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?,
            normalized_fingerprint = ?, authoritative_record_key = ?, content_digest = ?
        WHERE id = ?;
        """
        try conn.exec(
            updateLogSQL, resolvedTitle, resolvedRawScore, resolvedBand, resolvedUrl, resolvedFp,
            finalTestKey, finalUnitKey, finalEntityId, normFp, authKey, contentDigest, logId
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
                        let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(resolvedFp)
                        let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                            fingerprint: resolvedFp, sourceUrl: sourceUrl, skill: .writing, taskType: draft.taskType
                        ) ?? ""
                        let updateSQL = """
                        UPDATE writing_submissions SET test_name = ?, prompt_text = ?, image_paths_json = ?,
                            essay_text = ?, word_count = ?, duration_sec = ?, source_url = ?, capture_fingerprint = ?,
                            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?,
                            normalized_fingerprint = ?, authoritative_record_key = ?
                        WHERE id = ?;
                        """
                        try conn.exec(
                            updateSQL, testName, prompt, WritingSubmission.encodeImagePaths(mergedImages),
                            essay, wordCount, durationSec, sourceUrl, resolvedFp,
                            finalTestKey, finalUnitKey, finalEntityId, normFp, authKey, ex.id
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
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: fp, sourceUrl: trimmedUrl, skill: .writing, taskType: draft.taskType
            ) ?? ""
            let insertSQL = """
            INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, image_paths_json,
                essay_text, word_count, duration_sec, status, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status,
                normalized_fingerprint, authoritative_record_key)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'submitted', ?, ?, ?, ?, ?, 'active', ?, ?);
            """
            try conn.exec(
                insertSQL, practicedDate, draft.taskType.rawValue, draft.testName, draft.promptText,
                WritingSubmission.encodeImagePaths(incomingImages), draft.essayText,
                draft.wordCount, draft.durationSec, fp, trimmedUrl,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId,
                normFp, authKey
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
        let prevAudioByTurnId = Dictionary(uniqueKeysWithValues: existingTurns.map { ($0.id, $0.userAudioLocalPath.trimmed) })
        let persistedTurns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        for turn in persistedTurns {
            let localPath = turn.userAudioLocalPath.trimmed
            guard !localPath.isEmpty else { continue }
            if prevAudioByTurnId[turn.id] != localPath {
                _ = try appendSpeakingAudioTakeUnlocked(
                    speakingSessionId: sessionId,
                    speakingTurnId: turn.id,
                    reviewDrillId: nil,
                    sourceKind: "koolearn_capture",
                    audioLocalPath: localPath,
                    audioUrl: turn.userAudioUrl,
                    durationSec: turn.userAudioDurationSec,
                    transcript: turn.userTranscript,
                    on: conn
                )
            }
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
                        let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(resolvedFp)
                        let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                            fingerprint: resolvedFp, sourceUrl: resolvedUrl, skill: .speaking
                        ) ?? ""
                        let updateSessSQL = """
                        UPDATE speaking_sessions SET topic_title = ?, part_scope = ?, source_url = ?, capture_fingerprint = ?,
                            canonical_test_key = ?, canonical_unit_key = ?, source_entity_id = ?,
                            normalized_fingerprint = ?, authoritative_record_key = ?
                        WHERE id = ?;
                        """
                        try conn.exec(
                            updateSessSQL, resolvedTitle, resolvedScope, resolvedUrl, resolvedFp,
                            finalTestKey, finalUnitKey, finalEntityId, normFp, authKey, exSess.id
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
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: fp, sourceUrl: trimmedUrl, skill: .speaking
            ) ?? ""
            let insertSessSQL = """
            INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall,
                fc_score, lr_score, gra_score, p_score, review_json, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status,
                normalized_fingerprint, authoritative_record_key)
            VALUES (?, ?, ?, 'recorded', NULL, NULL, NULL, NULL, NULL, '{}', ?, ?, ?, ?, ?, 'active', ?, ?);
            """
            try conn.exec(
                insertSessSQL, practicedDate, topicTitle, partScope, fp, trimmedUrl,
                resolved.canonicalTestKey, resolved.canonicalUnitKey, resolved.sourceEntityId,
                normFp, authKey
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
}
