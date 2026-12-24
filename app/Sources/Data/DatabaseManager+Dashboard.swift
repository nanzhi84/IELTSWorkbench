import Darwin
import Foundation
import SQLite3

extension DatabaseManager {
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
            ReadCache.insertBounded(snapshot.closedLoop.clipLoop, forKey: dayKey, into: &cache.dashboardClipLoopSummaries, limit: ReadCache.maxDashboardEntries)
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

    private static let clipLoopSummaryAggSQL = """
    SELECT
        COUNT(*),
        COALESCE(SUM(CASE WHEN is_mastered != 0 THEN 1 ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN is_mastered = 0 THEN 1 ELSE 0 END), 0),
        COALESCE(SUM(CASE
            WHEN is_mastered != 0 THEN
                CASE WHEN anchor IS NOT NULL AND substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END
            WHEN recall_streak <= 0 THEN 1
            WHEN recall_streak = 1 THEN
                CASE WHEN anchor IS NULL OR substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END
            ELSE
                CASE WHEN anchor IS NULL OR substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END
        END), 0),
        COALESCE(SUM(CASE
            WHEN is_mastered = 0 AND recall_streak <= 0 THEN 0
            WHEN anchor IS NULL THEN 0
            WHEN (length(anchor) = 19 AND datetime(anchor) = anchor AND anchor >= '0001')
                 OR (length(anchor) = 10 AND date(anchor) = anchor AND anchor >= '0001')
            THEN 0
            ELSE 1
        END), 0)
    FROM (
        SELECT
            is_mastered,
            recall_streak,
            CASE
                WHEN is_mastered != 0 THEN COALESCE(last_recalled_at, mastered_at, updated_at)
                ELSE COALESCE(last_recalled_at, updated_at)
            END AS anchor
        FROM study_clips
    );
    """

    private func fetchDashboardClipLoopSummaryFallbackUnlocked(
        nowDay: Int, on conn: SQLiteConnection
    ) throws -> DashboardClipLoopSummary {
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
        let cutoffSpot = DateFormatting.formatCivilDayYMD(nowDay - StudyClipConsolidationEngine.longTermSpotCheckDays)
        let cutoff2 = DateFormatting.formatCivilDayYMD(nowDay - 2)
        let cutoff7 = DateFormatting.formatCivilDayYMD(nowDay - 7)
        if let row = try conn.queryOne(Self.clipLoopSummaryAggSQL, cutoffSpot, cutoff2, cutoff7, map: { r in
            (total: r.i(0), mastered: r.i(1), unmastered: r.i(2), readyDue: r.i(3), anomalies: r.i(4))
        }), row.anomalies == 0 {
            return DashboardClipLoopSummary(
                readyDueCount: row.readyDue, unmasteredCount: row.unmastered,
                masteredCount: row.mastered, totalCount: row.total
            )
        }
        return try fetchDashboardClipLoopSummaryFallbackUnlocked(nowDay: nowDay, on: conn)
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
        now: Date, includeClosedLoop: Bool, cachedClipLoop: DashboardClipLoopSummary? = nil, on conn: SQLiteConnection
    ) throws -> (snapshot: DashboardSnapshot, settings: [String: String], records: [OfficialBandRecord]) {
        let maxLogId = (try? conn.queryInt64(Self.maxPracticeLogIdSQL)) ?? 0
        let compactParts = try fetchCompactItemPartsTableUnlocked(maxLogId: maxLogId, on: conn)
        let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: maxLogId, compactParts: compactParts, dashboardMode: true, on: conn)
        let errorAcc = try accumulateObjectiveErrorCountsUnlocked(minExclusive: nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn)
        if includeClosedLoop {
            let aux = try fetchDashboardAuxUnlocked(now: now, includeClipLoop: cachedClipLoop == nil, on: conn)
            let closedLoopInputs = DashboardClosedLoopInputs(
                writingRows: aux.writing.rows, speakingRows: aux.speaking.rows,
                speakingTurnInfo: aux.speakingTurnInfo, drillCounts: aux.drillCounts,
                clipLoop: cachedClipLoop ?? aux.clipLoop ?? .empty, pendingCaptureCount: aux.pendingCount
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
        _ = refreshExternalDataVersionIfNeeded()
        let (fullHit, coreHit, clipHit, readEpochs, canCache, canCacheCore, canCacheClip) = cacheLock.withLock {
            () -> (DashboardSnapshot?, DashboardSnapshot?, DashboardClipLoopSummary?, DomainEpochs, Bool, Bool, Bool) in
            let fullBlocked = domainInFlight.hasAny(in: domains)
            let coreBlocked = domainInFlight.hasAny(in: coreDomains)
            let clipBlocked = domainInFlight.hasAny(in: .studyClips)
            return (
                fullBlocked ? nil : readCache.dashboardSnapshots[dayKey],
                coreBlocked ? nil : readCache.dashboardCoreSnapshots[dayKey],
                clipBlocked ? nil : readCache.dashboardClipLoopSummaries[dayKey],
                domainEpochs,
                !fullBlocked,
                !coreBlocked,
                !clipBlocked
            )
        }
        if let hit = fullHit {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return hit
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
        if let core = coreHit {
            let clipLoop: DashboardClipLoopSummary
            if let cachedClip = clipHit {
                clipLoop = cachedClip
            } else {
                let loadedClip = try performRead { try fetchDashboardClipLoopSummaryUnlocked(now: now, on: $0) }
                clipLoop = loadedClip
                if canCacheClip {
                    commitCache(domains: .studyClips, readEpochs: readEpochs) { cache in
                        ReadCache.insertBounded(loadedClip, forKey: dayKey, into: &cache.dashboardClipLoopSummaries, limit: ReadCache.maxDashboardEntries)
                    }
                }
            }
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
                    ReadCache.insertBounded(clipLoop, forKey: dayKey, into: &cache.dashboardClipLoopSummaries, limit: ReadCache.maxDashboardEntries)
                }
            }
            return merged
        }
        let attemptedParallel = canCache && !isInMemoryDatabase
        if attemptedParallel,
           let parallel = try fetchDashboardSnapshotParallelIfEligible(
               now: now, dayKey: dayKey, domains: domains, readEpochs: readEpochs, cachedClipLoop: clipHit
           )
        {
            return parallel
        }
        let serialCachedClipLoop = attemptedParallel ? nil : clipHit
        let payload = try performReadTx {
            try loadDashboardSerialUnlocked(now: now, includeClosedLoop: true, cachedClipLoop: serialCachedClipLoop, on: $0)
        }
        if canCache {
            commitDashboardCache(
                snapshot: payload.snapshot, settings: payload.settings, officialRecords: payload.records,
                dayKey: dayKey, domains: domains, readEpochs: readEpochs
            )
        } else {
            if canCacheCore {
                commitCache(domains: coreDomains, readEpochs: readEpochs) { cache in
                    ReadCache.insertBounded(payload.snapshot, forKey: dayKey, into: &cache.dashboardCoreSnapshots, limit: ReadCache.maxDashboardEntries)
                    if !domainInFlight.hasAny(in: .settings) && domainEpochs.matches(readEpochs, for: .settings) { cache.settings = payload.settings }
                    cache.officialBandRecords = payload.records
                    cache.dashboardDiagnostics = payload.snapshot.diagnostics
                    cache.pendingRawCaptureCount = payload.snapshot.pendingCaptureCount
                }
            }
            if canCacheClip && serialCachedClipLoop == nil {
                commitCache(domains: .studyClips, readEpochs: readEpochs) { cache in
                    ReadCache.insertBounded(payload.snapshot.closedLoop.clipLoop, forKey: dayKey, into: &cache.dashboardClipLoopSummaries, limit: ReadCache.maxDashboardEntries)
                }
            }
        }
        return payload.snapshot
    }

    private func fetchDashboardSnapshotParallelIfEligible(
        now: Date, dayKey: Int, domains: CacheDomain, readEpochs: DomainEpochs,
        cachedClipLoop: DashboardClipLoopSummary?
    ) throws -> DashboardSnapshot? {
        try performRead { conn0 -> DashboardSnapshot? in
            let maxLogId = (try? conn0.queryInt64(Self.maxPracticeLogIdSQL)) ?? 0
            let slots = maxLogId >= 30 ? acquireExtraReadSlots(maxExtra: cachedClipLoop == nil ? 3 : 2) : []
            if slots.isEmpty {
                let payload = try inReadTransaction(on: conn0) {
                    try loadDashboardSerialUnlocked(now: now, includeClosedLoop: true, cachedClipLoop: cachedClipLoop, on: conn0)
                }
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
            let clipSlot: ReadPoolSlot? = (cachedClipLoop == nil && slots.count >= 3) ? slots[2] : nil
            let clipBox = clipSlot.map { slot in
                dispatchReadSlot(slot, group: group) { conn in
                    try self.fetchDashboardClipLoopSummaryUnlocked(now: now, on: conn)
                }
            }
            let auxBox = auxSlot.map { slot in
                dispatchReadSlot(slot, group: group) { conn in
                    try self.inReadTransaction(on: conn) {
                        try self.fetchDashboardAuxUnlocked(now: now, includeClipLoop: cachedClipLoop == nil && clipSlot == nil, on: conn)
                    }
                }
            }
            let conn0Outcome = Result {
                try inReadTransaction(on: conn0) {
                    let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: maxLogId, compactParts: nil, dashboardMode: true, on: conn0)
                    let errorAcc = try accumulateObjectiveErrorCountsUnlocked(minExclusive: nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn0)
                    let inlineAux = auxSlot == nil ? try fetchDashboardAuxUnlocked(now: now, includeClipLoop: cachedClipLoop == nil, on: conn0) : nil
                    return (thin: thin, errorAcc: errorAcc, aux: inlineAux)
                }
            }
            group.wait()

            let main = try conn0Outcome.get()
            guard let compactParts = try partsBox.value?.get(),
                  let aux = try auxBox?.value?.get() ?? main.aux,
                  let clipLoop = try cachedClipLoop ?? clipBox?.value?.get() ?? aux.clipLoop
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
        var trendPoints: [SkillTrendPoint] = []
        trendPoints.reserveCapacity(officialRecords.count)

        let localTZ = DateFormatting.currentLocalTZSignature()
        var lastDateStr = ""
        var lastParsedDate: Date?

        for record in officialRecords {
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
        let overall = try BandCalculator.dashboardOverall(records: officialRecords)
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

    internal func fetchPracticeMaterialsUnlocked(logId: Int64, on conn: SQLiteConnection) throws -> [PracticeMaterial] {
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

    internal func upsertPracticeMaterialsUnlocked(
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

    internal static func isGenericTestName(_ name: String) -> Bool {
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

    public static func canonicalWritingComparisonText(_ raw: String) -> String {
        let normalizedQuotes = DataDomainUtil.normalizeSmartQuotes(raw, includeDouble: true, includeDashes: true)
        return DataDomainUtil.collapseWhitespace(normalizedQuotes).lowercased()
    }

    internal static func canonicalWritingPromptKey(_ raw: String) -> String {
        CaptureCanonicalIdentity.stripTimingPrefix(raw).lowercased()
    }

    internal static func writingParagraphCount(_ raw: String) -> Int {
        raw.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.count
    }

    internal static func extractKoolearnWritingQuestionId(from sourceUrl: String) -> String? {
        extractURLEntityId(
            from: sourceUrl, pathTokens: ["/write", "/writing"], queryKeys: ["id", "questionId", "question_id"],
            nonEntity: [
                "answer", "result", "end", "lyric", "index", "list", "practice",
                "report", "analysis", "test", "mock", "newmock", "paper", "practical",
            ],
            htmlRegex: koolearnWriteHtmlIdRegex
        )
    }

    internal static func pickRicherTitle(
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

    internal static func normalizeStoredQuestionType(_ raw: String) -> String {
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

    internal static let mediaGroupsSelectExprSQL = """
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
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        var totalCandidates = 0
        var totalDeleted = 0
        var totalReclaimedBytes: Int64 = 0
        var totalSkippedByAge = 0
        var totalStaleTempRemoved = 0
        var totalStaleTempReclaimedBytes: Int64 = 0
        var retryCount = 0
        var abortCount = 0
        var finalAbortReason: String?

        for attempt in 0..<2 {
            if attempt > 0 { retryCount += 1 }
            let dvBefore = queryVersionProbeDataVersion()
            let epochBefore = cacheLock.withLock { attachmentWriteEpoch }
            let referenced = try performReadTx { try collectReferencedAttachmentPathsUnlocked(on: $0) }
            let outcome = pruneOrphanAttachmentsGuarded(
                referenced: referenced, writeEpoch: epochBefore, dataVersion: dvBefore, minimumAgeSeconds: minimumAgeSeconds
            )
            totalCandidates += outcome.report.candidateCount
            totalDeleted += outcome.report.deletedCount
            totalReclaimedBytes += outcome.report.reclaimedBytes
            totalSkippedByAge += outcome.report.skippedByAgeCount
            totalStaleTempRemoved += outcome.report.staleTempRemovedCount
            totalStaleTempReclaimedBytes += outcome.report.staleTempReclaimedBytes
            if outcome.report.abortReason != nil {
                abortCount += 1
            }
            finalAbortReason = outcome.report.abortReason
            if !outcome.aborted || attempt == 1 { break }
        }

        let totalDurationMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
        let aggregated = AttachmentPruneReport(
            candidateCount: totalCandidates,
            deletedCount: totalDeleted,
            reclaimedBytes: totalReclaimedBytes,
            skippedByAgeCount: totalSkippedByAge,
            staleTempRemovedCount: totalStaleTempRemoved,
            staleTempReclaimedBytes: totalStaleTempReclaimedBytes,
            durationMs: totalDurationMs,
            abortReason: finalAbortReason
        )
        attachedObservabilityRecorder?.recordAttachmentOrphanPrune(
            aggregated,
            retryCount: retryCount,
            abortCount: abortCount,
            source: "database"
        )
        return totalDeleted
    }

    private func pruneOrphanAttachmentsGuarded(
        referenced: Set<String>, writeEpoch: UInt64, dataVersion: Int64?, minimumAgeSeconds: TimeInterval
    ) -> (report: AttachmentPruneReport, aborted: Bool) {
        func hasConcurrentAttachmentWrite() -> Bool {
            let localBusyOrMutated = cacheLock.withLock {
                inFlightWrites > 0 || attachmentWriteEpoch != writeEpoch
            }
            if localBusyOrMutated { return true }
            if let expectedDV = dataVersion {
                guard let dv = queryVersionProbeDataVersion(), dv == expectedDV else {
                    return true
                }
            }
            return false
        }
        if hasConcurrentAttachmentWrite() {
            return (AttachmentPruneReport(abortReason: "concurrent_write"), true)
        }
        var aborted = false
        let rawReport = attachmentStore.pruneOrphanAttachmentsDetailed(
            referencedPaths: referenced, minimumAgeSeconds: minimumAgeSeconds,
            shouldContinue: {
                if hasConcurrentAttachmentWrite() {
                    aborted = true
                    return false
                }
                return true
            }
        )
        let report: AttachmentPruneReport
        if aborted && rawReport.abortReason == "cancelled" {
            report = AttachmentPruneReport(
                candidateCount: rawReport.candidateCount,
                deletedCount: rawReport.deletedCount,
                reclaimedBytes: rawReport.reclaimedBytes,
                skippedByAgeCount: rawReport.skippedByAgeCount,
                staleTempRemovedCount: rawReport.staleTempRemovedCount,
                staleTempReclaimedBytes: rawReport.staleTempReclaimedBytes,
                durationMs: rawReport.durationMs,
                abortReason: "concurrent_write"
            )
        } else {
            report = rawReport
        }
        return (report, aborted)
    }

    private func collectReferencedAttachmentPathsUnlocked(on conn: SQLiteConnection) throws -> Set<String> {
        var referenced = Set<String>()
        let directSQL = """
        SELECT DISTINCT audio_local_path FROM practice_materials WHERE TRIM(audio_local_path) != ''
        UNION SELECT DISTINCT question_audio_local_path FROM speaking_turns WHERE TRIM(question_audio_local_path) != ''
        UNION SELECT DISTINCT user_audio_local_path FROM speaking_turns WHERE TRIM(user_audio_local_path) != ''
        UNION SELECT DISTINCT model_answer_audio_local_path FROM speaking_turns WHERE TRIM(model_answer_audio_local_path) != ''
        UNION SELECT DISTINCT user_audio_local_path FROM review_drills WHERE TRIM(user_audio_local_path) != ''
        UNION SELECT DISTINCT audio_local_path FROM speaking_audio_takes WHERE TRIM(audio_local_path) != '';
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
}
