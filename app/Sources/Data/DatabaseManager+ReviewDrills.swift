import Foundation
import SQLite3

extension DatabaseManager {
    internal static let writingSubmissionSelectColumnsSQL = """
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

    internal static let writingSubmissionSummarySelectColumnsSQL = """
    id, practiced_date, task_type, test_name,
    SUBSTR(
        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            SUBSTR(LTRIM(prompt_text, ' ' || char(9, 10, 13)), 1, 160),
            char(13), ' '), char(10), ' '), char(9), ' '),
            '  ', ' '), '  ', ' '), '  ', ' '), '  ', ' '),
        1, 48
    ) AS prompt_snippet,
    word_count, status, band_overall, tr_score, cc_score, lr_score, gra_score,
    CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review,
    capture_fingerprint, source_url,
    canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
    """

    public func fetchWritingSubmissionSummaries(includeArchived: Bool = false) throws -> [WritingSubmissionSummary] {
        try cachedRead(
            domains: CacheDomain.writingReadDomains,
            lookup: { includeArchived ? $0.writingSubmissionSummariesAll : $0.writingSubmissionSummaries },
            store: { if includeArchived { $0.writingSubmissionSummariesAll = $1 } else { $0.writingSubmissionSummaries = $1 } },
            load: { conn in
                let whereClause = includeArchived ? "" : "WHERE attempt_status = 'active' "
                let sql = "SELECT \(Self.writingSubmissionSummarySelectColumnsSQL) FROM writing_submissions \(whereClause)ORDER BY practiced_date DESC, id DESC;"
                return try conn.queryRows(sql, map: readWritingSubmissionSummaryRow)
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

    public struct WritingReviewScoreUpdate: Equatable, Hashable, Sendable {
        public var status: WritingStatus?
        public var trScore: Double?
        public var ccScore: Double?
        public var lrScore: Double?
        public var graScore: Double?
        public var bandOverall: Double?

        public init(
            status: WritingStatus? = nil, trScore: Double? = nil, ccScore: Double? = nil,
            lrScore: Double? = nil, graScore: Double? = nil, bandOverall: Double? = nil
        ) {
            self.status = status; self.trScore = trScore; self.ccScore = ccScore
            self.lrScore = lrScore; self.graScore = graScore; self.bandOverall = bandOverall
        }

        public var hasAnyScore: Bool {
            trScore != nil || ccScore != nil || lrScore != nil || graScore != nil || bandOverall != nil
        }

        public var hasAnyField: Bool { status != nil || hasAnyScore }
    }

    private static func validateCriterionScoreField(_ value: Double?, label: String) throws -> Double? {
        guard let value else { return nil }
        do { return try BandCalculator.validateCriterionScore(value) }
        catch { throw DatabaseError.invalidData("\(label): \(error.localizedDescription)") }
    }

    private static func validateOverallBandField(_ value: Double?, label: String) throws -> Double? {
        guard let value else { return nil }
        guard value.isFinite, (0.0...9.0).contains(value) else {
            throw DatabaseError.invalidData("\(label) \(value) is out of range 0.0...9.0.")
        }
        return value == 0.0 ? 0.0 : value
    }

    private static func resolveDerivedSubjectiveBand(
        incomingBand: Double?, incomingCriteria: [Double?],
        existingBand: Double?, existingCriteria: [Double?]
    ) throws -> (band: Double?, criteria: [Double?]) {
        let finalCriteria = zip(incomingCriteria, existingCriteria).map { $0 ?? $1 }
        let present = finalCriteria.compactMap { $0 }
        if present.count == 4 {
            do { return (try BandCalculator.skillBand(scores: present), finalCriteria) }
            catch { throw DatabaseError.invalidData(error.localizedDescription) }
        }
        return (incomingBand ?? existingBand, finalCriteria)
    }

    private static func validateWritingScoreUpdate(_ update: WritingReviewScoreUpdate) throws -> (
        status: WritingStatus?, band: Double?, criteria: [Double?], hasAnyScore: Bool
    ) {
        let band = try validateOverallBandField(update.bandOverall, label: "Writing band_overall")
        let criteria = [
            try validateCriterionScoreField(update.trScore, label: "Writing tr_score"),
            try validateCriterionScoreField(update.ccScore, label: "Writing cc_score"),
            try validateCriterionScoreField(update.lrScore, label: "Writing lr_score"),
            try validateCriterionScoreField(update.graScore, label: "Writing gra_score"),
        ]
        return (update.status, band, criteria, update.hasAnyScore)
    }

    public func updateWritingReviewJSON(id: Int64, reviewJSON: String) throws {
        try updateWritingReview(id: id, reviewJSON: reviewJSON)
    }

    @discardableResult
    public func updateWritingReview(
        id: Int64,
        reviewJSON: String? = nil,
        scores: WritingReviewScoreUpdate? = nil,
        drills: [ReviewDrillDraft]? = nil,
        strictDrills: Bool = true,
        resetDrillProgress: Bool = false
    ) throws -> ReviewDrillSyncResult? {
        let normalized = try reviewJSON.map(Self.canonicalizeWritingReviewJSON)
        let activeScores = (scores?.hasAnyField == true) ? try scores.map(Self.validateWritingScoreUpdate) : nil
        var domains: CacheDomain = .writing
        if activeScores != nil { domains.formUnion([.objectiveLogs, .dashboard]) }
        if drills != nil { domains.insert(.reviewDrills) }
        return try performWriteTx(invalidating: domains) { conn in
            guard let existing = try conn.queryOne(
                """
                SELECT status, band_overall, tr_score, cc_score, lr_score, gra_score, review_json
                FROM writing_submissions WHERE id = ? LIMIT 1;
                """,
                id,
                map: { r in (
                    status: WritingStatus(rawValue: r.str(0)) ?? .submitted,
                    band: r.optDbl(1),
                    criteria: [r.optDbl(2), r.optDbl(3), r.optDbl(4), r.optDbl(5)],
                    reviewJSON: r.str(6)
                ) }
            ) else {
                throw DatabaseError.invalidData("Writing submission \(id) not found.")
            }
            let finalStatus: WritingStatus
            let finalBand: Double?
            let finalCriteria: [Double?]
            if let vs = activeScores {
                if vs.hasAnyScore {
                    let resolved = try Self.resolveDerivedSubjectiveBand(
                        incomingBand: vs.band, incomingCriteria: vs.criteria,
                        existingBand: existing.band, existingCriteria: existing.criteria
                    )
                    finalBand = resolved.band
                    finalCriteria = resolved.criteria
                } else {
                    finalBand = existing.band
                    finalCriteria = existing.criteria
                }
                finalStatus = vs.status ?? ((vs.hasAnyScore && finalBand != nil) ? .graded : existing.status)
            } else {
                finalStatus = existing.status
                finalBand = existing.band
                finalCriteria = existing.criteria
            }
            let finalReviewJSON = normalized ?? existing.reviewJSON
            let rowChanged = finalStatus != existing.status
                || finalBand != existing.band
                || finalCriteria != existing.criteria
                || finalReviewJSON != existing.reviewJSON
            if rowChanged {
                try conn.exec(
                    """
                    UPDATE writing_submissions
                    SET status = ?, band_overall = ?, tr_score = ?, cc_score = ?, lr_score = ?, gra_score = ?, review_json = ?
                    WHERE id = ?;
                    """,
                    finalStatus.rawValue, finalBand, finalCriteria[0], finalCriteria[1], finalCriteria[2], finalCriteria[3],
                    finalReviewJSON, id
                )
            }
            guard let drills else { return nil }
            return try syncReviewDrillsUnlocked(
                target: .writingSubmission(id), drills: drills, strict: strictDrills,
                resetProgress: resetDrillProgress, on: conn
            )
        }
    }

    internal func readWritingSubmissionRow(_ r: SQLiteRow) -> WritingSubmission {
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

    internal func readWritingSubmissionSummaryRow(_ r: SQLiteRow) -> WritingSubmissionSummary {
        WritingSubmissionSummary(
            id: r.i64(0), practicedDate: r.str(1), taskType: WritingTaskType(rawValue: r.str(2)) ?? .task2,
            testName: r.str(3), promptSnippet: WritingSubmissionSummary.makePromptSnippet(from: r.str(4)), wordCount: r.i(5),
            status: WritingStatus(rawValue: r.str(6)) ?? .submitted,
            bandOverall: r.optDbl(7), trScore: r.optDbl(8), ccScore: r.optDbl(9), lrScore: r.optDbl(10), graScore: r.optDbl(11),
            hasReview: r.bool(12), captureFingerprint: r.str(13), sourceUrl: r.str(14),
            canonicalTestKey: r.str(15), canonicalUnitKey: r.str(16), sourceEntityId: r.str(17),
            attemptStatus: AttemptStatus(rawValue: r.str(18)) ?? .active
        )
    }

    private static func makeSpeakingSessionSelectColumnsSQL(reviewColumnSQL: String) -> String {
        """
        id, practiced_date, topic_title, part_scope, status,
        band_overall, fc_score, lr_score, gra_score, p_score,
        \(reviewColumnSQL),
        capture_fingerprint, source_url,
        canonical_test_key, canonical_unit_key, source_entity_id, attempt_status,
        \(Self.speakingCoveredPartsMaskSQL(sessionIdColumn: "speaking_sessions.id")) AS covered_parts_mask
        """
    }

    internal static let speakingSessionSummarySelectColumnsSQL = makeSpeakingSessionSelectColumnsSQL(
        reviewColumnSQL: "CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review"
    )

    private static let speakingSessionSelectColumnsSQL = makeSpeakingSessionSelectColumnsSQL(
        reviewColumnSQL: "review_json"
    )

    internal static let speakingTurnSelectColumnsSQL = """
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

    public func fetchSpeakingSessionSummaries(includeArchived: Bool = false) throws -> [SpeakingSessionSummary] {
        try cachedRead(
            domains: .speaking,
            lookup: { includeArchived ? $0.speakingSessionSummariesAll : $0.speakingSessionSummaries },
            store: { if includeArchived { $0.speakingSessionSummariesAll = $1 } else { $0.speakingSessionSummaries = $1 } },
            load: {
                let whereClause = includeArchived ? "" : "WHERE attempt_status = 'active' "
                return try $0.queryRows(
                    "SELECT \(Self.speakingSessionSummarySelectColumnsSQL) FROM speaking_sessions \(whereClause)ORDER BY practiced_date DESC, id DESC;",
                    map: readSpeakingSessionSummaryRow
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

    internal func fetchSpeakingSessionUnlocked(id: Int64, on conn: SQLiteConnection) throws -> SpeakingSession? {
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

    public func fetchSpeakingTurns(sessionIds: [Int64]) throws -> [Int64: [SpeakingTurn]] {
        guard !sessionIds.isEmpty else { return [:] }
        var seen = Set<Int64>()
        var uniqueIds: [Int64] = []
        uniqueIds.reserveCapacity(sessionIds.count)
        for sid in sessionIds where seen.insert(sid).inserted {
            uniqueIds.append(sid)
        }

        let state = inspectCache(domains: .speaking) { cache, _ -> (hits: [Int64: [SpeakingTurn]], missing: [Int64]) in
            var hits: [Int64: [SpeakingTurn]] = [:]
            var missing: [Int64] = []
            for sid in uniqueIds {
                if let cached = cache.speakingTurns[sid] { hits[sid] = cached }
                else { missing.append(sid) }
            }
            return (hits, missing)
        }

        var result: [Int64: [SpeakingTurn]] = state.value?.hits ?? [:]
        let missingIds: [Int64] = state.value?.missing ?? uniqueIds
        if missingIds.isEmpty {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return result
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)

        let loadedBySession: [Int64: [SpeakingTurn]] = try performRead { conn in
            var grouped: [Int64: [SpeakingTurn]] = Dictionary(minimumCapacity: missingIds.count)
            for sid in missingIds { grouped[sid] = [] }
            for offset in stride(from: 0, to: missingIds.count, by: 500) {
                let chunk = Array(missingIds[offset..<min(offset + 500, missingIds.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let sql = """
                    SELECT \(Self.speakingTurnSelectColumnsSQL) FROM speaking_turns
                    WHERE session_id IN (\(placeholders))
                    ORDER BY session_id ASC, part ASC, turn_order ASC, id ASC;
                    """
                try conn.forEachRow(sql, chunk, cacheable: false) { r in
                    let turn = readSpeakingTurnRow(r)
                    grouped[turn.sessionId, default: []].append(turn)
                }
            }
            return grouped
        }

        for (sid, turns) in loadedBySession { result[sid] = turns }
        if state.canCache {
            commitCache(domains: .speaking, readEpochs: state.epochs) { cache in
                for (sid, turns) in loadedBySession {
                    ReadCache.insertBounded(turns, forKey: sid, into: &cache.speakingTurns)
                }
            }
        }
        return result
    }

    internal func fetchSpeakingTurnsUnlocked(sessionId: Int64, on conn: SQLiteConnection) throws -> [SpeakingTurn] {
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

    internal static func matchExistingSpeakingTurn(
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

    internal static func indexSpeakingTurnsByKey(_ turns: [SpeakingTurn]) -> [String: SpeakingTurn] {
        var map: [String: SpeakingTurn] = [:]
        for turn in turns {
            if let key = DataDomainUtil.nonEmpty(turn.sourceQuestionKey)?.lowercased(), map[key] == nil {
                map[key] = turn
            }
        }
        return map
    }

    internal static let upsertSpeakingTurnSQL = """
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

    internal static func bindSpeakingTurnUpsert(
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
        let band = try validateOverallBandField(update.bandOverall, label: "Speaking band_overall")
        let fc = try validateCriterionScoreField(update.fcScore, label: "Speaking fc_score")
        let lr = try validateCriterionScoreField(update.lrScore, label: "Speaking lr_score")
        let gra = try validateCriterionScoreField(update.graScore, label: "Speaking gra_score")
        let p = try validateCriterionScoreField(update.pScore, label: "Speaking p_score")
        if let rev = update.reviewPayload {
            for c in rev.criteria {
                _ = try validateCriterionScoreField(c.score, label: "Speaking review.criteria[\(c.code)].score")
            }
        }
        return [band, fc, lr, gra, p]
    }

    private static func validateSpeakingReviewJSONCriteria(_ reviewJSON: String?) throws {
        guard let revStr = reviewJSON, !isClearedJSONObject(revStr),
              let decoded = SpeakingSessionReviewPayload.decode(from: revStr)
        else { return }
        for c in decoded.criteria {
            _ = try validateCriterionScoreField(c.score, label: "Speaking review.criteria[\(c.code)].score")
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
        let resolvedReview = try update.resolvedReviewJSON()
        try Self.validateSpeakingReviewJSONCriteria(resolvedReview)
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
        try Self.validateSpeakingReviewJSONCriteria(resolvedReviewJSON)
        let resolvedTurnAnalyses = try update.turns.map { try $0.resolvedAnalysisJSON() }
        let bands = try Self.validateSpeakingBandScores(update)
        let precomputedAudioBytes = precomputeAudioFileSizes(
            forRelativePaths: update.turns.flatMap { [$0.userAudioLocalPath, $0.modelAnswerAudioLocalPath] }
        )
        let domains: CacheDomain = drills != nil
            ? [.speaking, .objectiveLogs, .dashboard, .reviewDrills] : [.speaking, .objectiveLogs, .dashboard]
        return try performWriteTx(invalidating: domains, invalidateAttachments: true) { conn in
            let review = try updateSpeakingReviewUnlocked(
                sessionId: sessionId, update: update, resolvedReviewJSON: resolvedReviewJSON,
                resolvedTurnAnalyses: resolvedTurnAnalyses, bands: bands,
                precomputedAudioBytes: precomputedAudioBytes, on: conn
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
        precomputedAudioBytes: [String: Int64?]? = nil,
        on conn: SQLiteConnection
    ) throws -> SpeakingReviewUpdateResult {
        guard let exSess = try fetchSpeakingSessionUnlocked(id: sessionId, on: conn) else {
            throw DatabaseError.invalidData("Speaking session \(sessionId) not found.")
        }
        let exTurns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        let finalTopic = Self.preferNonEmpty(update.topicTitle, fallback: exSess.topicTitle)
        let finalScope = Self.preferNonEmpty(update.partScope, fallback: exSess.partScope)
        let finalDate = Self.preferNonEmpty(update.practicedDate, fallback: exSess.practicedDate)
        let hasAnyIncomingScore = bands.contains { $0 != nil }
        let exCriteria = [exSess.fcScore, exSess.lrScore, exSess.graScore, exSess.pScore]
        let resolvedBand: Double?
        let finalCriteria: [Double?]
        if hasAnyIncomingScore {
            let resolved = try Self.resolveDerivedSubjectiveBand(
                incomingBand: bands[0], incomingCriteria: Array(bands[1...4]),
                existingBand: exSess.bandOverall, existingCriteria: exCriteria
            )
            resolvedBand = resolved.band
            finalCriteria = resolved.criteria
        } else {
            resolvedBand = exSess.bandOverall
            finalCriteria = exCriteria
        }
        let finalStatus = update.status ?? ((hasAnyIncomingScore && resolvedBand != nil) ? .graded : exSess.status)
        let finalReviewJSON = resolvedReviewJSON ?? exSess.reviewJSON

        let updateSessSQL = """
        UPDATE speaking_sessions SET practiced_date = ?, topic_title = ?, part_scope = ?, status = ?,
            band_overall = ?, fc_score = ?, lr_score = ?, gra_score = ?, p_score = ?, review_json = ?
        WHERE id = ?;
        """
        try conn.exec(
            updateSessSQL, finalDate, finalTopic, finalScope, finalStatus.rawValue,
            resolvedBand, finalCriteria[0], finalCriteria[1], finalCriteria[2], finalCriteria[3], finalReviewJSON, sessionId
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
        let refreshedTurns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        for turn in refreshedTurns {
            let prev = turnsById[turn.id]
            let newUserPath = turn.userAudioLocalPath.trimmed
            if !newUserPath.isEmpty && prev?.userAudioLocalPath.trimmed != newUserPath {
                _ = try appendSpeakingAudioTakeUnlocked(
                    speakingSessionId: sessionId,
                    speakingTurnId: turn.id,
                    reviewDrillId: nil,
                    sourceKind: "cli_review_update",
                    audioLocalPath: newUserPath,
                    audioUrl: turn.userAudioUrl,
                    precomputedAudioBytes: precomputedAudioBytes,
                    durationSec: turn.userAudioDurationSec,
                    transcript: turn.userTranscript,
                    on: conn
                )
            } else if !newUserPath.isEmpty && !turn.userTranscript.trimmed.isEmpty {
                try conn.exec(
                    """
                    UPDATE speaking_audio_takes
                    SET transcript = ?
                    WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND is_active = 1
                      AND audio_local_path = ? AND TRIM(transcript) = '';
                    """,
                    turn.userTranscript, turn.id, newUserPath
                )
            }
            let newModelPath = turn.modelAnswerAudioLocalPath.trimmed
            if !newModelPath.isEmpty && prev?.modelAnswerAudioLocalPath.trimmed != newModelPath {
                _ = try appendSpeakingAudioTakeUnlocked(
                    speakingSessionId: sessionId,
                    speakingTurnId: turn.id,
                    reviewDrillId: nil,
                    sourceKind: "model_answer_audio",
                    audioLocalPath: newModelPath,
                    precomputedAudioBytes: precomputedAudioBytes,
                    durationSec: turn.modelAnswerAudioDurationSec,
                    transcript: turn.modelAnswerText,
                    on: conn
                )
            }
        }
        return SpeakingReviewUpdateResult(
            session: refreshed, turns: refreshedTurns,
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

    internal func precomputeAudioFileSizes(forRelativePaths paths: [String?]) -> [String: Int64?] {
        var sizes: [String: Int64?] = [:]
        for rawPath in paths {
            guard let cleanPath = DataDomainUtil.nonEmpty(rawPath) else { continue }
            if sizes.index(forKey: cleanPath) == nil {
                sizes.updateValue(attachmentStore.fileSizeBytes(forRelativePath: cleanPath), forKey: cleanPath)
            }
        }
        return sizes
    }

    @discardableResult
    internal func appendSpeakingAudioTakeUnlocked(
        speakingSessionId: Int64,
        speakingTurnId: Int64,
        reviewDrillId: Int64? = nil,
        sourceKind: String,
        audioLocalPath: String,
        audioUrl: String = "",
        obsSessionId: String = "",
        runId: String = "",
        audioSHA256: String = "",
        audioBytes: Int64? = nil,
        precomputedAudioBytes: [String: Int64?]? = nil,
        durationSec: Double? = nil,
        sampleRate: Int? = nil,
        channelCount: Int? = nil,
        transcript: String = "",
        agyFeedback: String = "",
        reviewStatus: String = "",
        on conn: SQLiteConnection
    ) throws -> Int64 {
        guard let cleanPath = DataDomainUtil.nonEmpty(audioLocalPath) else {
            throw DatabaseError.invalidData("audioLocalPath must not be empty when appending speaking_audio_takes.")
        }
        let cleanSource = DataDomainUtil.nonEmpty(sourceKind) ?? "drill_submitted"
        let cleanDuration = durationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let resolvedBytes: Int64?
        if let audioBytes {
            resolvedBytes = audioBytes
        } else if let precomputedAudioBytes, let entry = precomputedAudioBytes[cleanPath] {
            resolvedBytes = entry
        } else {
            resolvedBytes = attachmentStore.fileSizeBytes(forRelativePath: cleanPath)
        }

        let existingActive: (id: Int64, path: String)?
        let maxIndex: Int
        if let reviewDrillId {
            existingActive = try conn.queryOne(
                "SELECT id, audio_local_path FROM speaking_audio_takes WHERE review_drill_id = ? AND source_kind = ? AND is_active = 1 ORDER BY id DESC LIMIT 1;",
                reviewDrillId, cleanSource
            ) { ($0.i64(0), $0.str(1)) }
            maxIndex = Int((try conn.queryInt64(
                "SELECT COALESCE(MAX(take_index), 0) FROM speaking_audio_takes WHERE review_drill_id = ? AND source_kind = ?;",
                reviewDrillId, cleanSource
            )) ?? 0)
        } else {
            existingActive = try conn.queryOne(
                "SELECT id, audio_local_path FROM speaking_audio_takes WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ? AND is_active = 1 ORDER BY id DESC LIMIT 1;",
                speakingTurnId, cleanSource
            ) { ($0.i64(0), $0.str(1)) }
            maxIndex = Int((try conn.queryInt64(
                "SELECT COALESCE(MAX(take_index), 0) FROM speaking_audio_takes WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ?;",
                speakingTurnId, cleanSource
            )) ?? 0)
        }

        if let active = existingActive, active.path.trimmed == cleanPath {
            if !transcript.trimmed.isEmpty || !agyFeedback.trimmed.isEmpty || !reviewStatus.trimmed.isEmpty || cleanDuration != nil {
                try conn.exec(
                    """
                    UPDATE speaking_audio_takes
                    SET duration_sec = COALESCE(?, duration_sec),
                        transcript = CASE WHEN TRIM(?) != '' THEN ? ELSE transcript END,
                        agy_feedback = CASE WHEN TRIM(?) != '' THEN ? ELSE agy_feedback END,
                        review_status = CASE WHEN TRIM(?) != '' THEN ? ELSE review_status END
                    WHERE id = ?;
                    """,
                    cleanDuration, transcript, transcript, agyFeedback, agyFeedback, reviewStatus, reviewStatus, active.id
                )
            }
            return active.id
        }

        let insertSQL = """
        INSERT INTO speaking_audio_takes (
            created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
            source_kind, take_index, run_id, is_active, superseded_by_take_id,
            audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
            sample_rate, channel_count, transcript, agy_feedback, review_status
        ) VALUES (
            datetime('now', 'localtime'), ?, ?, ?, ?,
            ?, ?, ?, 1, NULL,
            ?, ?, ?, ?, ?,
            ?, ?, ?, ?, ?
        );
        """
        try conn.exec(
            insertSQL,
            obsSessionId, speakingSessionId, speakingTurnId, reviewDrillId,
            cleanSource, maxIndex + 1, runId,
            cleanPath, audioUrl, audioSHA256, resolvedBytes, cleanDuration,
            sampleRate.map(Int64.init), channelCount.map(Int64.init), transcript, agyFeedback, reviewStatus
        )
        let newTakeId = sqlite3_last_insert_rowid(conn.handle)
        if let reviewDrillId {
            try conn.exec(
                "UPDATE speaking_audio_takes SET is_active = 0, superseded_by_take_id = ? WHERE review_drill_id = ? AND source_kind = ? AND is_active = 1 AND id != ?;",
                newTakeId, reviewDrillId, cleanSource, newTakeId
            )
        } else {
            try conn.exec(
                "UPDATE speaking_audio_takes SET is_active = 0, superseded_by_take_id = ? WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ? AND is_active = 1 AND id != ?;",
                newTakeId, speakingTurnId, cleanSource, newTakeId
            )
        }
        return newTakeId
    }

    public func fetchLatestSpeakingAudioTakeId(
        speakingTurnId: Int64? = nil,
        reviewDrillId: Int64? = nil,
        sourceKind: String? = nil
    ) throws -> Int64? {
        try performRead { conn in
            var clauses: [String] = []
            var intVals: [Int64] = []
            var strVals: [String] = []
            if let tid = speakingTurnId { clauses.append("speaking_turn_id = ?"); intVals.append(tid) }
            if let did = reviewDrillId { clauses.append("review_drill_id = ?"); intVals.append(did) }
            if let sk = DataDomainUtil.nonEmpty(sourceKind) { clauses.append("source_kind = ?"); strVals.append(sk) }
            guard !clauses.isEmpty else { return nil }
            let whereSQL = "WHERE " + clauses.joined(separator: " AND ")
            return try conn.queryInt64(
                "SELECT id FROM speaking_audio_takes \(whereSQL) ORDER BY is_active DESC, take_index DESC, id DESC LIMIT 1;",
                intVals, strVals, cacheable: false
            )
        }
    }

    @discardableResult
    public func submitSpokenReviewDrillRecording(
        drillID: Int64,
        audioLocalPath: String,
        audioDurationSec: Double? = nil,
        obsSessionId: String = "",
        runId: String = "",
        audioSHA256: String = "",
        audioBytes: Int64? = nil,
        sampleRate: Int? = nil,
        channelCount: Int? = nil
    ) throws -> ReviewDrillRecord {
        guard let cleanPath = DataDomainUtil.nonEmpty(audioLocalPath) else {
            throw DatabaseError.invalidData("audioLocalPath must not be empty.")
        }
        let cleanDuration = audioDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let precomputedAudioBytes: [String: Int64?]? = audioBytes == nil
            ? [cleanPath: attachmentStore.fileSizeBytes(forRelativePath: cleanPath)]
            : nil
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
            if let sid = updated.speakingSessionId, let tid = updated.speakingTurnId {
                _ = try appendSpeakingAudioTakeUnlocked(
                    speakingSessionId: sid,
                    speakingTurnId: tid,
                    reviewDrillId: updated.id,
                    sourceKind: "drill_submitted",
                    audioLocalPath: cleanPath,
                    obsSessionId: obsSessionId,
                    runId: runId,
                    audioSHA256: audioSHA256,
                    audioBytes: audioBytes,
                    precomputedAudioBytes: precomputedAudioBytes,
                    durationSec: cleanDuration,
                    sampleRate: sampleRate,
                    channelCount: channelCount,
                    reviewStatus: ReviewDrillStatus.submitted.rawValue,
                    on: conn
                )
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
                let statusRaw = (item.passed ? ReviewDrillStatus.passed : .retry).rawValue
                guard let updated = try conn.queryOne(
                    updateSQL, statusRaw,
                    item.transcript, item.feedback, item.drillId, map: readReviewDrillRow
                ) ?? nil else { throw DatabaseError.invalidData("Review drill \(item.drillId) not found after grading.") }
                try conn.exec(
                    """
                    UPDATE speaking_audio_takes
                    SET transcript = ?, agy_feedback = ?, review_status = ?
                    WHERE review_drill_id = ? AND is_active = 1;
                    """,
                    item.transcript, item.feedback, statusRaw, item.drillId
                )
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
                    let subs: [(id: Int64, title: String, status: String, hasReview: Bool, date: String)] = try conn.queryRows(
                        """
                        SELECT id, test_name, status,
                               CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review,
                               practiced_date
                        FROM writing_submissions
                        WHERE attempt_status = 'active'
                        ORDER BY practiced_date DESC, id DESC;
                        """
                    ) { ($0.i64(0), $0.str(1), $0.str(2), $0.bool(3), $0.str(4)) }
                    let withDrills = subs.map(\.id).filter { !(byWriting[$0]?.isEmpty ?? true) }
                    var essayBySub: [Int64: String] = [:]
                    if !withDrills.isEmpty {
                        essayBySub.reserveCapacity(withDrills.count)
                        for off in stride(from: 0, to: withDrills.count, by: 400) {
                            let slice = Array(withDrills[off..<min(off + 400, withDrills.count)])
                            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
                            try conn.forEachRow("SELECT id, essay_text FROM writing_submissions WHERE id IN (\(ph));", slice, cacheable: false) {
                                essayBySub[$0.i64(0)] = $0.str(1)
                            }
                        }
                    }
                    for sub in subs {
                        let drills = byWriting[sub.id] ?? []
                        let isGraded = sub.status == WritingStatus.graded.rawValue || sub.hasReview || !drills.isEmpty
                        scanned.append(buildInspectDrillItem(
                            skill: .writing, targetType: "writing_submission", recordId: sub.id,
                            title: sub.title.trimmed.isEmpty ? "Writing #\(sub.id)" : sub.title, practicedDate: sub.date,
                            isGraded: isGraded, wrongOrGuessedCount: nil, drills: drills,
                            context: drills.isEmpty ? nil : ReviewDrillAlignmentContext(essayText: essayBySub[sub.id] ?? ""),
                            speakingTurnMeta: [:], includeDrillsWhenNotSubmittedOnly: false, submittedOnly: submittedOnly,
                            allAlignmentErrors: &allErrors
                        ))
                    }
                case .speaking:
                    var analyzed = Set<Int64>()
                    try conn.forEachRow(
                        """
                        SELECT session_id
                        FROM speaking_turns
                        GROUP BY session_id
                        HAVING MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) = 1;
                        """
                    ) { analyzed.insert($0.i64(0)) }
                    let sessions: [(id: Int64, title: String, date: String, status: String, hasReview: Bool)] = try conn.queryRows(
                        """
                        SELECT id, topic_title, practiced_date, status,
                               CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review
                        FROM speaking_sessions
                        WHERE attempt_status = 'active'
                        ORDER BY practiced_date DESC, id DESC;
                        """
                    ) { ($0.i64(0), $0.str(1), $0.str(2), $0.str(3), $0.bool(4)) }
                    let withDrills = sessions.map(\.id).filter { !(bySpeaking[$0]?.isEmpty ?? true) }
                    var turnIdsBySession: [Int64: Set<Int64>] = [:], turnMeta: [Int64: SpeakingTurnDrillMeta] = [:]
                    if !withDrills.isEmpty {
                        turnIdsBySession.reserveCapacity(withDrills.count)
                        for off in stride(from: 0, to: withDrills.count, by: 400) {
                            let slice = Array(withDrills[off..<min(off + 400, withDrills.count)])
                            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
                            try conn.forEachRow("SELECT session_id, id FROM speaking_turns WHERE session_id IN (\(ph));", slice, cacheable: false) {
                                turnIdsBySession[$0.i64(0), default: []].insert($0.i64(1))
                            }
                        }
                        if submittedOnly {
                            var submittedTurnIdSet = Set<Int64>()
                            for sid in withDrills {
                                for d in bySpeaking[sid] ?? [] where d.reviewStatus == .submitted {
                                    if let tid = d.speakingTurnId { submittedTurnIdSet.insert(tid) }
                                }
                            }
                            let submittedTurnIds = Array(submittedTurnIdSet)
                            if !submittedTurnIds.isEmpty {
                                turnMeta.reserveCapacity(submittedTurnIds.count)
                                for off in stride(from: 0, to: submittedTurnIds.count, by: 400) {
                                    let slice = Array(submittedTurnIds[off..<min(off + 400, submittedTurnIds.count)])
                                    let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
                                    try conn.forEachRow(
                                        "SELECT id, part, examiner_question, model_answer_text, user_transcript FROM speaking_turns WHERE id IN (\(ph));",
                                        slice, cacheable: false
                                    ) {
                                        turnMeta[$0.i64(0)] = SpeakingTurnDrillMeta(
                                            part: $0.i(1), examinerQuestion: $0.str(2),
                                            modelAnswerText: $0.str(3), originalUserTranscript: $0.str(4)
                                        )
                                    }
                                }
                            }
                        }
                    }
                    for sess in sessions {
                        let drills = bySpeaking[sess.id] ?? []
                        let isGraded = sess.status == SpeakingStatus.graded.rawValue || sess.hasReview || analyzed.contains(sess.id) || !drills.isEmpty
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

    private func readSpeakingSessionSummaryRow(_ r: SQLiteRow) -> SpeakingSessionSummary {
        SpeakingSessionSummary(
            id: r.i64(0), practicedDate: r.str(1), topicTitle: r.str(2), partScope: r.str(3),
            status: SpeakingStatus(rawValue: r.str(4)) ?? .recorded,
            bandOverall: r.optDbl(5), fcScore: r.optDbl(6), lrScore: r.optDbl(7), graScore: r.optDbl(8), pScore: r.optDbl(9),
            hasReview: r.bool(10), captureFingerprint: r.str(11), sourceUrl: r.str(12),
            canonicalTestKey: r.str(13), canonicalUnitKey: r.str(14), sourceEntityId: r.str(15),
            attemptStatus: AttemptStatus(rawValue: r.str(16)) ?? .active,
            coveredParts: Self.decodePartsMask(r.i(17))
        )
    }

    internal func readSpeakingTurnRow(_ r: SQLiteRow) -> SpeakingTurn {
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

    internal func countPendingRawCapturesUnlocked(on conn: SQLiteConnection) throws -> Int {
        Int(try conn.queryInt64("SELECT COUNT(*) FROM raw_captures WHERE status = 'pending';") ?? 0)
    }

}
