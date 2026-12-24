import Darwin
import Foundation
import SQLite3

extension DatabaseManager {
    internal func openAndInitialize() throws {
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
            do {
                try executeRaw(Self.writeSessionPragmasSQL, on: conn)
                let probe: ColdOpenProbe?
                if isInMemoryDatabase {
                    probe = nil
                } else {
                    do {
                        probe = try queryColdOpenProbeUnlocked(on: conn)
                    } catch {
                        probe = nil
                        recordNonFatalDatabaseError(
                            code: "cold_open_probe_failed",
                            context: "Cold-open SQLite probe failed; falling back to direct schema checks",
                            error: error
                        )
                    }
                }
                if let probe {
                    if probe.userVersion > Self.currentUserVersion {
                        throw DatabaseError.unsupportedFutureSchema(found: probe.userVersion, supported: Self.currentUserVersion)
                    }
                    if probe.userVersion > 0 && probe.userVersion < Self.minimumSupportedUserVersion {
                        throw DatabaseError.unsupportedLegacySchema(found: probe.userVersion, minimum: Self.minimumSupportedUserVersion)
                    }
                    if probe.isWAL, probe.userVersion == Self.currentUserVersion, probe.schemaReady {
                        self.lastWriteConnDataVersion = probe.dataVersion
                        self.hasWriteConnDataVersion = true
                        return
                    }
                }
                if !isInMemoryDatabase && (probe == nil || probe?.userVersion == 0) {
                    do {
                        let pageCount = try conn.queryInt64("PRAGMA page_count;", cacheable: false) ?? 0
                        if pageCount == 0 {
                            do {
                                try executeRaw(Self.autoVacuumIncrementalPragmaSQL, on: conn)
                            } catch {
                                recordNonFatalDatabaseError(
                                    code: "auto_vacuum_pragma_failed",
                                    context: "Failed setting PRAGMA auto_vacuum = INCREMENTAL",
                                    error: error
                                )
                            }
                        }
                    } catch {
                        recordNonFatalDatabaseError(
                            code: "page_count_probe_failed",
                            context: "Failed querying PRAGMA page_count during open",
                            error: error
                        )
                    }
                }
                if probe?.isWAL != true { try executeRaw(Self.journalModeWALPragmaSQL, on: conn) }
                try ensureSchemaUnlocked(on: conn, knownUserVersion: probe?.userVersion, knownSchemaReady: probe?.schemaReady)
                do {
                    if let writerDV = try conn.queryDataVersion() {
                        self.lastWriteConnDataVersion = writerDV
                        self.hasWriteConnDataVersion = true
                    }
                } catch {
                    recordNonFatalDatabaseError(
                        code: "data_version_probe_failed",
                        context: "Failed querying initial writer PRAGMA data_version",
                        error: error
                    )
                }
            } catch {
                conn.close()
                self.writeConn = nil
                throw error
            }
        }
    }

    internal typealias ColdOpenProbe = (isWAL: Bool, schemaReady: Bool, userVersion: Int64, dataVersion: Int64)

    internal static func extractIndexNames(from sql: String) -> [String] {
        sql.split(separator: "\n").compactMap { line in
            guard let range = line.range(of: "IF NOT EXISTS ") else { return nil }
            let name = line[range.upperBound...].prefix { !$0.isWhitespace }
            return name.isEmpty ? nil : String(name)
        }
    }

    internal static let expectedSchemaIndexNames: [String] = extractIndexNames(from: schemaIndexesSQL)

    internal static func sqlQuotedList(_ items: [String]) -> String { items.map { "'\($0)'" }.joined(separator: ", ") }

    internal static let fastSchemaReadySQL = """
    SELECT CASE WHEN
        SUM(CASE WHEN type = 'table' AND name IN (
            'settings', 'practice_logs', 'question_items', 'practice_materials', 'raw_captures',
            'writing_submissions', 'speaking_sessions', 'speaking_turns', 'study_clips',
            'review_drills', 'obs_sessions', 'obs_ui_events', 'obs_input_events',
            'obs_audio_play_spans', 'obs_audio_events', 'obs_capture_runs', 'obs_perf_samples',
            'speaking_audio_takes'
        ) THEN 1 ELSE 0 END) = 18
        AND SUM(CASE WHEN type = 'index' AND name IN (\(sqlQuotedList(expectedSchemaIndexNames))) THEN 1 ELSE 0 END) = \(expectedSchemaIndexNames.count)
    THEN 1 ELSE 0 END FROM sqlite_master;
    """

    internal static let coldOpenProbeSQL = """
    SELECT (SELECT journal_mode FROM pragma_journal_mode), (SELECT user_version FROM pragma_user_version),
           (SELECT data_version FROM pragma_data_version),
           (\(fastSchemaReadySQL.trimmingCharacters(in: CharacterSet(charactersIn: "; \n\r\t"))));
    """

    internal func queryColdOpenProbeUnlocked(on conn: SQLiteConnection) throws -> ColdOpenProbe? {
        try conn.queryOne(Self.coldOpenProbeSQL, cacheable: false) { r in
            (r.str(0).lowercased() == "wal", r.i64(3) == 1, r.i64(1), r.i64(2))
        }
    }

    public func verifySchemaProbeErrorPropagation() throws {
        let closedConn = try openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        closedConn.close()
        try ensureSchemaUnlocked(on: closedConn)
    }

    internal func ensureSchemaUnlocked(
        on conn: SQLiteConnection, knownUserVersion: Int64? = nil, knownSchemaReady: Bool? = nil
    ) throws {
        let uv: Int64
        if let knownUserVersion {
            uv = knownUserVersion
        } else {
            guard let queriedUV = try conn.queryInt64("PRAGMA user_version;", cacheable: false) else {
                throw DatabaseError.invalidData("PRAGMA user_version returned no rows.")
            }
            uv = queriedUV
        }
        if uv > Self.currentUserVersion {
            throw DatabaseError.unsupportedFutureSchema(found: uv, supported: Self.currentUserVersion)
        }
        if uv > 0 && uv < Self.minimumSupportedUserVersion {
            throw DatabaseError.unsupportedLegacySchema(found: uv, minimum: Self.minimumSupportedUserVersion)
        }
        if uv == Self.currentUserVersion {
            let ready: Bool
            if let knownSchemaReady {
                ready = knownSchemaReady
            } else {
                ready = (try conn.queryInt64(Self.fastSchemaReadySQL, cacheable: false) ?? 0) == 1
            }
            if ready { return }
        }

        if !isInMemoryDatabase && uv > 0 && uv < Self.currentUserVersion {
            let snap = try createBackupSnapshotUnlocked(
                from: conn,
                toDirectory: nil,
                prefix: "pre-v\(Self.currentUserVersion)",
                keepCount: 7
            )
            ObsLog.database.info(
                "Created pre-migration snapshot before v\(uv)->v\(Self.currentUserVersion) upgrade: \(snap.backup_path, privacy: .public)"
            )
        }

        try inTransaction(on: conn) {
            guard let txUV = try conn.queryInt64("PRAGMA user_version;", cacheable: false) else {
                throw DatabaseError.invalidData("PRAGMA user_version returned no rows inside migration transaction.")
            }
            if txUV > Self.currentUserVersion {
                throw DatabaseError.unsupportedFutureSchema(found: txUV, supported: Self.currentUserVersion)
            }
            if txUV > 0 && txUV < Self.minimumSupportedUserVersion {
                throw DatabaseError.unsupportedLegacySchema(found: txUV, minimum: Self.minimumSupportedUserVersion)
            }
            try executeRaw(Self.schemaSQL, on: conn)
            try ensureV13SchemaMigrationUnlocked(currentUserVersion: txUV, on: conn)
            try ensureV14SchemaMigrationUnlocked(currentUserVersion: txUV, on: conn)
            try ensureV15SchemaMigrationUnlocked(currentUserVersion: txUV, on: conn)
            try executeRaw("DROP INDEX IF EXISTS idx_sturns_session_qkey;", on: conn)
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

    internal static func decodePartsMask(_ mask: Int) -> [Int] {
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
        let hasUniqueIndexes = (try conn.queryInt64(
            """
            SELECT CASE WHEN COUNT(*) = 4 THEN 1 ELSE 0 END FROM sqlite_master
            WHERE type = 'index' AND name IN (
                'idx_logs_active_canonical', 'idx_writing_active_canonical',
                'idx_speaking_active_canonical', 'idx_sturns_session_qkey_uniq'
            );
            """, cacheable: false
        ) ?? 0) == 1
        guard uv < 1300 || addedAnyColumn || !hasUniqueIndexes else { return }

        // Normalize any legacy untrimmed source_test values so idx_clips_skill_source hits cleanly without TRIM()
        try executeRaw("UPDATE study_clips SET source_test = TRIM(source_test) WHERE source_test != TRIM(source_test);", on: conn)

        // 1. Deduplicate case-variant speaking_turns inside the same session before creating idx_sturns_session_qkey_uniq.
        //    Preserve EVERY non-empty field (transcript, audio paths, durations, analysis, model answer) from merged duplicates
        //    and log a warning if differing non-empty transcripts exist (respecting authentic raw attempt preservation).
        struct TurnMigRow {
            let id: Int64, sessionId: Int64, keyLower: String, hasAnalysis: Bool, hasTranscript: Bool
            let hasLocalUserAudio: Bool, examinerQuestion: String
            let qUrl: String, qLocal: String, qDuration: Double?
            let uUrl: String, uLocal: String, uDuration: Double?
            let transcript: String, analysis: String, modelText: String, modelLocal: String, modelDuration: Double?
        }
        var dupTurnGroups: [String: [TurnMigRow]] = [:]
        try conn.forEachRow(
            """
            SELECT id, session_id, LOWER(source_question_key), analysis_json, user_transcript,
                   examiner_question, question_audio_url, question_audio_local_path, question_audio_duration_sec,
                   user_audio_url, user_audio_local_path, user_audio_duration_sec,
                   model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec
            FROM speaking_turns WHERE source_question_key != '';
            """, cacheable: false
        ) { r in
            let sid = r.i64(1), keyLower = r.str(2)
            let analysis = r.str(3), tr = r.str(4), uLocal = r.str(10)
            dupTurnGroups["\(sid)|\(keyLower)", default: []].append(TurnMigRow(
                id: r.i64(0), sessionId: sid, keyLower: keyLower,
                hasAnalysis: !analysis.trimmed.isEmpty && analysis.trimmed != "{}",
                hasTranscript: !tr.trimmed.isEmpty,
                hasLocalUserAudio: !uLocal.trimmed.isEmpty,
                examinerQuestion: r.str(5),
                qUrl: r.str(6), qLocal: r.str(7), qDuration: r.optDbl(8),
                uUrl: r.str(9), uLocal: uLocal, uDuration: r.optDbl(11),
                transcript: tr, analysis: analysis, modelText: r.str(12), modelLocal: r.str(13), modelDuration: r.optDbl(14)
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
            var (examinerQ, qUrl, qLocal, qDur, uUrl, uLocal, uDur, tr, analysis, mText, mLocal, mDur) = (
                keeper.examinerQuestion, keeper.qUrl, keeper.qLocal, keeper.qDuration,
                keeper.uUrl, keeper.uLocal, keeper.uDuration,
                keeper.transcript, keeper.analysis, keeper.modelText, keeper.modelLocal, keeper.modelDuration
            )
            for dup in sorted.dropFirst() {
                if !tr.trimmed.isEmpty && !dup.transcript.trimmed.isEmpty && tr.trimmed != dup.transcript.trimmed {
                    ObsLog.database.warning(
                        "v13 speaking_turns merge: differing non-empty user_transcript for session_id=\(keeper.sessionId) key='\(keeper.keyLower, privacy: .public)' keeper_id=\(keeper.id) (len=\(tr.count)) vs dup_id=\(dup.id) (len=\(dup.transcript.count)); keeping keeper transcript (pre-migration backup saved)."
                    )
                }
                if !uLocal.trimmed.isEmpty && !dup.uLocal.trimmed.isEmpty && uLocal.trimmed != dup.uLocal.trimmed {
                    ObsLog.database.warning(
                        "v13 speaking_turns merge: differing non-empty user_audio_local_path for session_id=\(keeper.sessionId) key='\(keeper.keyLower, privacy: .public)' keeper_id=\(keeper.id) vs dup_id=\(dup.id); keeping keeper audio."
                    )
                }
                if examinerQ.trimmed.isEmpty && !dup.examinerQuestion.trimmed.isEmpty { examinerQ = dup.examinerQuestion }
                if qUrl.trimmed.isEmpty && !dup.qUrl.trimmed.isEmpty { qUrl = dup.qUrl }
                if qLocal.trimmed.isEmpty && !dup.qLocal.trimmed.isEmpty { qLocal = dup.qLocal }
                if qDur == nil, let d = dup.qDuration { qDur = d }
                if uUrl.trimmed.isEmpty && !dup.uUrl.trimmed.isEmpty { uUrl = dup.uUrl }
                if uLocal.trimmed.isEmpty && !dup.uLocal.trimmed.isEmpty { uLocal = dup.uLocal }
                if uDur == nil, let d = dup.uDuration { uDur = d }
                if tr.trimmed.isEmpty && !dup.transcript.trimmed.isEmpty { tr = dup.transcript }
                if (analysis.trimmed.isEmpty || analysis.trimmed == "{}") && dup.hasAnalysis { analysis = dup.analysis }
                if mText.trimmed.isEmpty && !dup.modelText.trimmed.isEmpty { mText = dup.modelText }
                if mLocal.trimmed.isEmpty && !dup.modelLocal.trimmed.isEmpty { mLocal = dup.modelLocal }
                if mDur == nil, let d = dup.modelDuration { mDur = d }
                try conn.exec("UPDATE review_drills SET speaking_turn_id = ? WHERE speaking_turn_id = ?;", keeper.id, dup.id)
                try conn.exec("DELETE FROM speaking_turns WHERE id = ?;", dup.id)
            }
            try conn.exec(
                """
                UPDATE speaking_turns SET examiner_question = ?,
                    question_audio_url = ?, question_audio_local_path = ?, question_audio_duration_sec = ?,
                    user_audio_url = ?, user_audio_local_path = ?, user_audio_duration_sec = ?,
                    user_transcript = ?, analysis_json = ?,
                    model_answer_text = ?, model_answer_audio_local_path = ?, model_answer_audio_duration_sec = ?
                WHERE id = ?;
                """,
                examinerQ, qUrl, qLocal, qDur, uUrl, uLocal, uDur, tr, analysis, mText, mLocal, mDur, keeper.id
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

    private func ensureV14SchemaMigrationUnlocked(currentUserVersion uv: Int64, on conn: SQLiteConnection) throws {
        var addedAnyColumn = false
        let uiV14Columns: [(name: String, def: String)] = [
            ("source", "TEXT NOT NULL DEFAULT 'native'"),
            ("surface", "TEXT NOT NULL DEFAULT ''"),
            ("control_id", "TEXT NOT NULL DEFAULT ''"),
            ("trace_id", "TEXT"),
        ]
        let existingUICols = try tableColumnNamesUnlocked(table: "obs_ui_events", on: conn)
        for col in uiV14Columns where !existingUICols.contains(col.name) {
            try executeRaw("ALTER TABLE obs_ui_events ADD COLUMN \(col.name) \(col.def);", on: conn)
            addedAnyColumn = true
        }

        let audioSpanV14Columns: [(name: String, def: String)] = [
            ("skill", "TEXT NOT NULL DEFAULT 'listening'"),
            ("entity_type", "TEXT NOT NULL DEFAULT 'practice_log'"),
            ("entity_id", "INTEGER NOT NULL DEFAULT 0"),
            ("speaking_turn_id", "INTEGER"),
            ("review_drill_id", "INTEGER"),
            ("bar_surface", "TEXT NOT NULL DEFAULT ''"),
            ("track_kind", "TEXT NOT NULL DEFAULT ''"),
            ("audio_take_id", "INTEGER"),
            ("audio_local_path", "TEXT NOT NULL DEFAULT ''"),
            ("play_session_id", "TEXT NOT NULL DEFAULT ''"),
            ("track_duration_sec", "REAL"),
            ("wall_listened_ms", "INTEGER"),
            ("end_reason", "TEXT NOT NULL DEFAULT ''"),
            ("coverage_ratio", "REAL"),
        ]
        let existingAudioSpanCols = try tableColumnNamesUnlocked(table: "obs_audio_play_spans", on: conn)
        for col in audioSpanV14Columns where !existingAudioSpanCols.contains(col.name) {
            try executeRaw("ALTER TABLE obs_audio_play_spans ADD COLUMN \(col.name) \(col.def);", on: conn)
            addedAnyColumn = true
        }

        guard uv < 1400 || addedAnyColumn else { return }

        // 1. Backfill obs_audio_play_spans skill / entity_type / entity_id to separate speaking vs listening spans.
        try executeRaw(
            """
            UPDATE obs_audio_play_spans
            SET skill = 'speaking', entity_type = 'speaking_session', entity_id = log_id
            WHERE trigger LIKE 'speaking:%'
              AND (skill != 'speaking' OR entity_type != 'speaking_session' OR entity_id = 0);
            """,
            on: conn
        )
        try executeRaw(
            """
            UPDATE obs_audio_play_spans
            SET skill = 'listening', entity_type = 'practice_log', entity_id = log_id
            WHERE trigger NOT LIKE 'speaking:%' AND entity_id = 0;
            """,
            on: conn
        )

        // 2. Backfill obs_ui_events.trace_id from legacy meta_json for indexed trace timeline lookups.
        var traceBackfills: [(id: Int64, traceId: String)] = []
        try conn.forEachRow(
            """
            SELECT id, meta_json FROM obs_ui_events
            WHERE trace_id IS NULL AND meta_json IS NOT NULL AND INSTR(meta_json, '"trace_id"') > 0;
            """,
            cacheable: false
        ) { r in
            guard let data = r.str(1).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rawTrace = obj["trace_id"] as? String,
                  let tid = DataDomainUtil.nonEmpty(rawTrace)
            else { return }
            traceBackfills.append((r.i64(0), tid))
        }
        if !traceBackfills.isEmpty {
            try conn.execBatch("UPDATE obs_ui_events SET trace_id = ? WHERE id = ?;", items: traceBackfills, cacheable: false) { stmt, item in
                bindParams(stmt, item.traceId, item.id)
            }
        }

        // 3. Idempotently seed speaking_audio_takes from existing speaking_turns & spoken_retell review_drills.
        try executeRaw(
            """
            INSERT INTO speaking_audio_takes (
                created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
                source_kind, take_index, run_id, is_active, superseded_by_take_id,
                audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
                sample_rate, channel_count, transcript, agy_feedback, review_status
            )
            SELECT datetime('now', 'localtime'), '', st.session_id, st.id, NULL,
                   'koolearn_capture', 1, '', 1, NULL,
                   TRIM(st.user_audio_local_path), st.user_audio_url, '', NULL, st.user_audio_duration_sec,
                   NULL, NULL, st.user_transcript, '', ''
            FROM speaking_turns st
            WHERE TRIM(st.user_audio_local_path) != ''
              AND NOT EXISTS (
                  SELECT 1 FROM speaking_audio_takes sat
                  WHERE sat.speaking_turn_id = st.id
                    AND sat.review_drill_id IS NULL
                    AND sat.source_kind = 'koolearn_capture'
                    AND sat.audio_local_path = TRIM(st.user_audio_local_path)
              );
            """,
            on: conn
        )
        try executeRaw(
            """
            INSERT INTO speaking_audio_takes (
                created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
                source_kind, take_index, run_id, is_active, superseded_by_take_id,
                audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
                sample_rate, channel_count, transcript, agy_feedback, review_status
            )
            SELECT datetime('now', 'localtime'), '', rd.speaking_session_id, rd.speaking_turn_id, rd.id,
                   'drill_submitted', 1, '', 1, NULL,
                   TRIM(rd.user_audio_local_path), '', '', NULL, rd.user_audio_duration_sec,
                   NULL, NULL, rd.user_transcript, rd.agy_feedback, rd.review_status
            FROM review_drills rd
            WHERE rd.skill = 'speaking'
              AND rd.speaking_session_id IS NOT NULL
              AND rd.speaking_turn_id IS NOT NULL
              AND TRIM(rd.user_audio_local_path) != ''
              AND NOT EXISTS (
                  SELECT 1 FROM speaking_audio_takes sat
                  WHERE sat.review_drill_id = rd.id
                    AND sat.source_kind = 'drill_submitted'
                    AND sat.audio_local_path = TRIM(rd.user_audio_local_path)
              );
            """,
            on: conn
        )
    }

    private func ensureV15SchemaMigrationUnlocked(currentUserVersion uv: Int64, on conn: SQLiteConnection) throws {
        var addedAnyColumn = false
        let tableColumns: [(table: String, cols: [(name: String, def: String)])] = [
            ("practice_logs", [
                ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
                ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
                ("content_digest", "TEXT NOT NULL DEFAULT ''"),
            ]),
            ("writing_submissions", [
                ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
                ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
            ]),
            ("speaking_sessions", [
                ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
                ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
            ]),
            ("speaking_turns", [
                ("user_audio_match_key", "TEXT NOT NULL DEFAULT ''"),
            ]),
        ]
        for (table, cols) in tableColumns {
            let existing = try tableColumnNamesUnlocked(table: table, on: conn)
            for col in cols where !existing.contains(col.name) {
                try executeRaw("ALTER TABLE \(table) ADD COLUMN \(col.name) \(col.def);", on: conn)
                addedAnyColumn = true
            }
        }

        guard uv < 1500 || addedAnyColumn else { return }

        // 1. Backfill practice_logs normalized_fingerprint, authoritative_record_key, and content_digest
        var itemsByLog: [Int64: [Int: (user: String, correct: String)]] = [:]
        try conn.forEachRow(
            "SELECT log_id, q_num, user_answer, correct_answer FROM question_items;",
            cacheable: false
        ) { r in
            let qNum = r.i(1)
            guard qNum > 0 else { return }
            itemsByLog[r.i64(0), default: [:]][qNum] = (
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(2)),
                CaptureCanonicalIdentity.normalizeAnswerToken(r.str(3))
            )
        }

        var logUpdates: [(normFp: String, authKey: String, digest: String, id: Int64)] = []
        try conn.forEachRow(
            "SELECT id, skill, capture_fingerprint, source_url FROM practice_logs;",
            cacheable: false
        ) { r in
            let id = r.i64(0)
            guard let skill = r.skill(1) else { return }
            let fp = r.str(2), url = r.str(3)
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(fingerprint: fp, sourceUrl: url, skill: skill) ?? ""
            let digest: String
            if let qMap = itemsByLog[id], !qMap.isEmpty {
                digest = CaptureCanonicalIdentity.objectiveContentDigest(skill: skill, normalizedItemsByQNum: qMap)
            } else {
                digest = ""
            }
            logUpdates.append((normFp, authKey, digest, id))
        }
        if !logUpdates.isEmpty {
            try conn.execBatch(
                "UPDATE practice_logs SET normalized_fingerprint = ?, authoritative_record_key = ?, content_digest = ? WHERE id = ?;",
                items: logUpdates, cacheable: false
            ) { stmt, item in
                bindParams(stmt, item.normFp, item.authKey, item.digest, item.id)
            }
        }

        // 2. Backfill writing_submissions normalized_fingerprint and authoritative_record_key
        var writingUpdates: [(normFp: String, authKey: String, id: Int64)] = []
        try conn.forEachRow(
            "SELECT id, task_type, capture_fingerprint, source_url FROM writing_submissions;",
            cacheable: false
        ) { r in
            let id = r.i64(0)
            let taskType = WritingTaskType(rawValue: r.str(1))
            let fp = r.str(2), url = r.str(3)
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: fp, sourceUrl: url, skill: .writing, taskType: taskType
            ) ?? ""
            writingUpdates.append((normFp, authKey, id))
        }
        if !writingUpdates.isEmpty {
            try conn.execBatch(
                "UPDATE writing_submissions SET normalized_fingerprint = ?, authoritative_record_key = ? WHERE id = ?;",
                items: writingUpdates, cacheable: false
            ) { stmt, item in
                bindParams(stmt, item.normFp, item.authKey, item.id)
            }
        }

        // 3. Backfill speaking_sessions normalized_fingerprint and authoritative_record_key
        var speakingUpdates: [(normFp: String, authKey: String, id: Int64)] = []
        try conn.forEachRow(
            "SELECT id, capture_fingerprint, source_url FROM speaking_sessions;",
            cacheable: false
        ) { r in
            let id = r.i64(0)
            let fp = r.str(1), url = r.str(2)
            let normFp = CaptureCanonicalIdentity.normalizeLookupFingerprint(fp)
            let authKey = CaptureCanonicalIdentity.authoritativeRecordKey(
                fingerprint: fp, sourceUrl: url, skill: .speaking
            ) ?? ""
            speakingUpdates.append((normFp, authKey, id))
        }
        if !speakingUpdates.isEmpty {
            try conn.execBatch(
                "UPDATE speaking_sessions SET normalized_fingerprint = ?, authoritative_record_key = ? WHERE id = ?;",
                items: speakingUpdates, cacheable: false
            ) { stmt, item in
                bindParams(stmt, item.normFp, item.authKey, item.id)
            }
        }

        // 4. Backfill speaking_turns user_audio_match_key
        var turnUpdates: [(matchKey: String, id: Int64)] = []
        try conn.forEachRow(
            "SELECT id, user_audio_url FROM speaking_turns WHERE TRIM(user_audio_url) != '';",
            cacheable: false
        ) { r in
            let key = Self.canonicalSpeakingAudioMatchKey(r.str(1))
            if !key.isEmpty {
                turnUpdates.append((key, r.i64(0)))
            }
        }
        if !turnUpdates.isEmpty {
            try conn.execBatch(
                "UPDATE speaking_turns SET user_audio_match_key = ? WHERE id = ?;",
                items: turnUpdates, cacheable: false
            ) { stmt, item in
                bindParams(stmt, item.matchKey, item.id)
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
}
