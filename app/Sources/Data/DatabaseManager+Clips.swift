import Darwin
import Foundation
import SQLite3

extension DatabaseManager {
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

    internal func invalidateStudyClipDedupCacheUnlocked(keepingCapacity: Bool = true) {
        studyClipDedupCache = nil
        studyClipDedupById.removeAll(keepingCapacity: keepingCapacity)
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
        let fileStampUnchanged = isExternalFileStampUnchanged()
        let resetEpoch: UInt64 = cacheLock.withLock { studyClipDedupResetEpoch }
        if studyClipDedupCache != nil && resetEpoch == studyClipDedupBuiltResetEpoch && fileStampUnchanged {
            return true
        }
        let writerDV: Int64?
        if isInMemoryDatabase {
            writerDV = nil
        } else {
            do {
                writerDV = try conn.queryDataVersion()
            } catch {
                writerDV = nil
                recordNonFatalDatabaseError(
                    code: "clips_data_version_probe_failed",
                    context: "Study clip dedup cache PRAGMA data_version probe failed",
                    error: error
                )
            }
        }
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

    public func fetchClippedTexts(skill: Skill, sourceTests: [String]) throws -> [String] {
        guard !sourceTests.isEmpty else { return [] }
        var normalizedSources: [String] = []
        normalizedSources.reserveCapacity(sourceTests.count)
        var seenSources = Set<String>()
        seenSources.reserveCapacity(sourceTests.count)
        for raw in sourceTests {
            let trimmed = raw.trimmed
            if seenSources.insert(trimmed).inserted {
                normalizedSources.append(trimmed)
            }
        }
        let cacheKey = ClippedTextsCacheKey(skill: skill, sourceTests: normalizedSources)
        return try cachedRead(
            domains: .studyClips,
            lookup: { $0.clippedTextsBySource[cacheKey] },
            store: { ReadCache.insertBounded($1, forKey: cacheKey, into: &$0.clippedTextsBySource) },
            load: { conn in
                let placeholders = Array(repeating: "?", count: normalizedSources.count).joined(separator: ", ")
                let sql = """
                    SELECT selected_text FROM study_clips
                    WHERE skill = ? AND source_test IN (\(placeholders))
                    ORDER BY created_at DESC, id DESC;
                    """
                var texts: [String] = []
                var seenTexts = Set<String>()
                try conn.forEachRow(sql, skill.rawValue, normalizedSources, cacheable: normalizedSources.count <= 4) { r in
                    let text = r.str(0)
                    if !text.isEmpty && seenTexts.insert(text).inserted {
                        texts.append(text)
                    }
                }
                return texts
            }
        )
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
                ? (["skill = ?", "source_test = ''"], [skill.rawValue])
                : (["skill = ?", "source_test = ?"], [skill.rawValue, trimmed])
        case .unclassified(let skill): return (["skill = ?", "source_test = ''"], [skill.rawValue])
        }
    }

    private static let consolidationSummaryAllSQL = """
    SELECT is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at FROM study_clips;
    """

    public func fetchConsolidationSummary(
        filter: ClipNavigationFilter = .all, now: Date = Date(), calendar: Calendar = .current
    ) throws -> StudyClipConsolidationSummary {
        let (clauses, params) = Self.clipFilterClauses(for: filter)
        let sql = clauses.isEmpty
            ? Self.consolidationSummaryAllSQL
            : "SELECT is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at FROM study_clips WHERE \(clauses.joined(separator: " AND "));"
        return try performRead { conn in
            guard calendar.identifier == .gregorian,
                  calendar.timeZone == TimeZone.current,
                  let nowDay = StudyClipConsolidationEngine.currentLocalGregorianCivilDay(for: now)
            else {
                let projs = try conn.queryRows(sql, params) { r in
                    StudyClipLoopProjection(
                        isMastered: r.bool(0), recallStreak: r.i(1),
                        lastRecalledAt: r.optStr(2), masteredAt: r.optStr(3), updatedAt: r.str(4)
                    )
                }
                return StudyClipConsolidationEngine.computeConsolidationSummary(from: projs, now: now, calendar: calendar)
            }
            var total = 0
            var readyDue = 0
            var coolingDown = 0
            var earliest: Int?
            @inline(__always) func elapsedFromCol(_ stmt: OpaquePointer, _ col: Int32) -> Int? {
                guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
                let len = Int(sqlite3_column_bytes(stmt, col))
                return StudyClipConsolidationEngine.parseLocalGregorianCivilDay(utf8: ptr, count: len)
                    .map { max(0, nowDay - $0) }
            }
            try conn.forEachRow(sql, params) { r in
                total += 1
                if r.bool(0) {
                    let el = elapsedFromCol(r.stmt, 2) ?? elapsedFromCol(r.stmt, 3) ?? elapsedFromCol(r.stmt, 4)
                    if let el, el >= StudyClipConsolidationEngine.longTermSpotCheckDays {
                        readyDue += 1
                    }
                } else {
                    let streak = r.i(1)
                    if streak <= 0 {
                        readyDue += 1
                    } else {
                        let required = (streak == 1 ? 2 : 7)
                        let col: Int32 = sqlite3_column_type(r.stmt, 2) != SQLITE_NULL ? 2 : 4
                        if let el = elapsedFromCol(r.stmt, col), el < required {
                            let rem = required - el
                            coolingDown += 1
                            earliest = earliest.map { min($0, rem) } ?? rem
                        } else {
                            readyDue += 1
                        }
                    }
                }
            }
            return StudyClipConsolidationSummary(
                totalCount: total, readyDueCount: readyDue,
                coolingDownCount: coolingDown, earliestNextReadyDays: earliest
            )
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
            SELECT skill, source_test, COUNT(*), MAX(created_at)
            FROM study_clips \(whereClause) GROUP BY skill, source_test;
            """
        var rawBuckets: [ClipSourceBucket] = []
        var totalCount = 0
        try conn.forEachRow(sql, baseParams) { r in
            let count = r.i(2)
            totalCount += count
            guard let skill = r.skill(0) else { return }
            let source = r.str(1).trimmed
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
                        SELECT id FROM study_clips WHERE skill = ? AND source_test = ? AND LOWER(TRIM(selected_text)) = ?;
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

    internal struct LastUTF8StringCache {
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

    internal struct FastSourceTestPool {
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
}
