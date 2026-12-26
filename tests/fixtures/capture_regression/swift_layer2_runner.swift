import Foundation
import IELTSData
import IELTSWeb
import SQLite3

struct Layer2TaskInput: Decodable {
    let taskId: String
    let dbName: String
    let payloadJson: String
    let persist: Bool?
    let allowClearGuessed: Bool?
    let checkLocalMediaCache: Bool?
}

struct Layer2BatchRequest: Decodable {
    let dbDir: String
    let tasks: [Layer2TaskInput]
}

struct ObjectiveMaterialSummary: Encodable {
    let part: Int
    let title: String
    let contentBlockCount: Int
    let questionGroupCount: Int
    let audioUrl: String
    let imageUrls: [String]
}

struct ObjectiveDraftSummary: Encodable {
    let skill: String
    let testName: String
    let captureFingerprint: String
    let sourceUrl: String
    let rawScore: Int
    let totalQuestions: Int
    let bandScore: Double?
    let questionCount: Int
    let qNums: [Int]
    let distinctParts: [Int]
    let questionTypes: [String]
    let explanationCount: Int
    let materialCount: Int
    let materials: [ObjectiveMaterialSummary]
}

struct WritingDraftSummary: Encodable {
    let taskType: String
    let testName: String
    let captureFingerprint: String
    let sourceUrl: String
    let promptLength: Int
    let essayLength: Int
    let wordCount: Int
    let paragraphCount: Int
    let imageUrl: String
    let extraImageUrls: [String]
    let essayText: String
    let promptText: String
}

struct SpeakingQuestionSummary: Encodable {
    let part: Int
    let turnOrder: Int
    let sourceQuestionKey: String
    let examinerQuestion: String
    let questionAudioUrl: String
    let userAudioUrl: String
}

struct SpeakingDraftSummary: Encodable {
    let topicTitle: String
    let partScope: String
    let practicedDate: String
    let captureFingerprint: String
    let sourceUrl: String
    let questionCount: Int
    let recordedQuestionCount: Int
    let promptAudioCount: Int
    let questions: [SpeakingQuestionSummary]
}

struct SnapshotDraftSummary: Encodable {
    let sourceUrl: String
    let pageTitle: String
    let skillHint: String
    let status: String
}

struct DBPracticeLogRow: Encodable {
    let id: Int64
    let skill: String
    let testName: String
    let rawScore: Int?
    let totalQuestions: Int
    let captureFingerprint: String
    let sourceUrl: String
    let canonicalTestKey: String
    let canonicalUnitKey: String
    let attemptStatus: String
    let questionItemCount: Int
    let materialCount: Int
}

struct DBWritingSubmissionRow: Encodable {
    let id: Int64
    let taskType: String
    let testName: String
    let status: String
    let wordCount: Int
    let captureFingerprint: String
    let sourceUrl: String
    let canonicalTestKey: String
    let canonicalUnitKey: String
    let attemptStatus: String
}

struct DBSpeakingSessionRow: Encodable {
    let id: Int64
    let topicTitle: String
    let partScope: String
    let status: String
    let practicedDate: String
    let captureFingerprint: String
    let sourceUrl: String
    let canonicalTestKey: String
    let canonicalUnitKey: String
    let sourceEntityId: String
    let attemptStatus: String
    let turnCount: Int
}

struct DBInspectionSummary: Encodable {
    let persisted: Bool
    let savedId: Int64?
    let dbError: String?
    let integrityOk: Bool
    let foreignKeysOk: Bool
    let practiceLogCount: Int
    let questionItemCount: Int
    let practiceMaterialCount: Int
    let writingSubmissionCount: Int
    let speakingSessionCount: Int
    let speakingTurnCount: Int
    let rawCaptureCount: Int
    let richnessBeforeTier: Int?
    let richnessBeforeScore: Int?
    let richnessAfterTier: Int?
    let richnessAfterScore: Int?
    let practiceLogs: [DBPracticeLogRow]
    let writingSubmissions: [DBWritingSubmissionRow]
    let speakingSessions: [DBSpeakingSessionRow]
}

struct Layer2TaskResult: Encodable {
    let taskId: String
    let dbName: String
    let draftKind: String
    let sourceUrl: String
    let pageKind: String
    let outerFingerprint: String
    let resolvedFingerprint: String
    let parseMs: Double
    let dbMs: Double
    let errorCode: String?
    let errorDetail: String?
    let diagnostics: [CaptureParseDiagnostic]
    let bridgeTelemetry: CaptureBridgeTelemetry?
    let audit: CaptureQualityAuditResult
    let objective: ObjectiveDraftSummary?
    let writing: WritingDraftSummary?
    let speaking: SpeakingDraftSummary?
    let snapshot: SnapshotDraftSummary?
    let dbSummary: DBInspectionSummary
}

struct Layer2BatchResponse: Encodable {
    let results: [Layer2TaskResult]
}

func withStmt<T>(_ db: OpaquePointer?, _ sql: String, fallback: T, _ body: (OpaquePointer?) -> T) -> T {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return fallback }
    defer { sqlite3_finalize(stmt) }
    return body(stmt)
}

func columnString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
    sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? ""
}

func inspectDatabase(
    at dbPath: String,
    persisted: Bool,
    savedId: Int64?,
    dbError: String?,
    richnessBefore: PersistedCaptureRichness?,
    richnessAfter: PersistedCaptureRichness?
) -> DBInspectionSummary {
    var conn: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &conn, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        return DBInspectionSummary(
            persisted: persisted, savedId: savedId,
            dbError: dbError ?? "Failed to open SQLite DB for read-only inspection",
            integrityOk: false, foreignKeysOk: false,
            practiceLogCount: 0, questionItemCount: 0, practiceMaterialCount: 0,
            writingSubmissionCount: 0, speakingSessionCount: 0, speakingTurnCount: 0, rawCaptureCount: 0,
            richnessBeforeTier: richnessBefore?.tier, richnessBeforeScore: richnessBefore?.detailScore,
            richnessAfterTier: richnessAfter?.tier, richnessAfterScore: richnessAfter?.detailScore,
            practiceLogs: [], writingSubmissions: [], speakingSessions: []
        )
    }
    defer { sqlite3_close(conn) }

    func countTable(_ table: String) -> Int {
        withStmt(conn, "SELECT COUNT(*) FROM \(table);", fallback: -1) { stmt in
            sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    let integrity = withStmt(conn, "PRAGMA integrity_check;", fallback: "") { stmt in
        sqlite3_step(stmt) == SQLITE_ROW ? columnString(stmt, 0) : ""
    }.lowercased() == "ok"

    let fkErrors = withStmt(conn, "PRAGMA foreign_key_check;", fallback: -1) { stmt in
        var n = 0
        while sqlite3_step(stmt) == SQLITE_ROW { n += 1 }
        return n
    }

    let logsSQL = """
    SELECT pl.id, pl.skill, pl.test_name, pl.raw_score,
           (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id),
           COALESCE(pl.capture_fingerprint, ''), COALESCE(pl.source_url, ''),
           COALESCE(pl.canonical_test_key, ''), COALESCE(pl.canonical_unit_key, ''),
           COALESCE(pl.attempt_status, 'active'),
           (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id),
           (SELECT COUNT(*) FROM practice_materials pm WHERE pm.log_id = pl.id)
    FROM practice_logs pl ORDER BY pl.id ASC;
    """
    let logRows: [DBPracticeLogRow] = withStmt(conn, logsSQL, fallback: []) { stmt in
        var rows: [DBPracticeLogRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(DBPracticeLogRow(
                id: sqlite3_column_int64(stmt, 0),
                skill: columnString(stmt, 1),
                testName: columnString(stmt, 2),
                rawScore: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3)),
                totalQuestions: Int(sqlite3_column_int64(stmt, 4)),
                captureFingerprint: columnString(stmt, 5),
                sourceUrl: columnString(stmt, 6),
                canonicalTestKey: columnString(stmt, 7),
                canonicalUnitKey: columnString(stmt, 8),
                attemptStatus: columnString(stmt, 9),
                questionItemCount: Int(sqlite3_column_int64(stmt, 10)),
                materialCount: Int(sqlite3_column_int64(stmt, 11))
            ))
        }
        return rows
    }

    let writingSQL = """
    SELECT ws.id, ws.task_type, ws.test_name, ws.status, ws.word_count,
           COALESCE(ws.capture_fingerprint, ''), COALESCE(ws.source_url, ''),
           COALESCE(ws.canonical_test_key, ''), COALESCE(ws.canonical_unit_key, ''),
           COALESCE(ws.attempt_status, 'active')
    FROM writing_submissions ws ORDER BY ws.id ASC;
    """
    let writingRows: [DBWritingSubmissionRow] = withStmt(conn, writingSQL, fallback: []) { stmt in
        var rows: [DBWritingSubmissionRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(DBWritingSubmissionRow(
                id: sqlite3_column_int64(stmt, 0),
                taskType: columnString(stmt, 1),
                testName: columnString(stmt, 2),
                status: columnString(stmt, 3),
                wordCount: Int(sqlite3_column_int64(stmt, 4)),
                captureFingerprint: columnString(stmt, 5),
                sourceUrl: columnString(stmt, 6),
                canonicalTestKey: columnString(stmt, 7),
                canonicalUnitKey: columnString(stmt, 8),
                attemptStatus: columnString(stmt, 9)
            ))
        }
        return rows
    }

    let speakingSQL = """
    SELECT ss.id, ss.topic_title, ss.part_scope, ss.status, ss.practiced_date,
           COALESCE(ss.capture_fingerprint, ''), COALESCE(ss.source_url, ''),
           COALESCE(ss.canonical_test_key, ''), COALESCE(ss.canonical_unit_key, ''),
           COALESCE(ss.source_entity_id, ''), COALESCE(ss.attempt_status, 'active'),
           (SELECT COUNT(*) FROM speaking_turns st WHERE st.session_id = ss.id)
    FROM speaking_sessions ss ORDER BY ss.id ASC;
    """
    let speakingRows: [DBSpeakingSessionRow] = withStmt(conn, speakingSQL, fallback: []) { stmt in
        var rows: [DBSpeakingSessionRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(DBSpeakingSessionRow(
                id: sqlite3_column_int64(stmt, 0),
                topicTitle: columnString(stmt, 1),
                partScope: columnString(stmt, 2),
                status: columnString(stmt, 3),
                practicedDate: columnString(stmt, 4),
                captureFingerprint: columnString(stmt, 5),
                sourceUrl: columnString(stmt, 6),
                canonicalTestKey: columnString(stmt, 7),
                canonicalUnitKey: columnString(stmt, 8),
                sourceEntityId: columnString(stmt, 9),
                attemptStatus: columnString(stmt, 10),
                turnCount: Int(sqlite3_column_int64(stmt, 11))
            ))
        }
        return rows
    }

    return DBInspectionSummary(
        persisted: persisted, savedId: savedId, dbError: dbError,
        integrityOk: integrity, foreignKeysOk: fkErrors == 0,
        practiceLogCount: countTable("practice_logs"),
        questionItemCount: countTable("question_items"),
        practiceMaterialCount: countTable("practice_materials"),
        writingSubmissionCount: countTable("writing_submissions"),
        speakingSessionCount: countTable("speaking_sessions"),
        speakingTurnCount: countTable("speaking_turns"),
        rawCaptureCount: countTable("raw_captures"),
        richnessBeforeTier: richnessBefore?.tier, richnessBeforeScore: richnessBefore?.detailScore,
        richnessAfterTier: richnessAfter?.tier, richnessAfterScore: richnessAfter?.detailScore,
        practiceLogs: logRows, writingSubmissions: writingRows, speakingSessions: speakingRows
    )
}

@main
struct CaptureBenchmarkLayer2Runner {
    static func main() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let inputData = try FileHandle.standardInput.readToEnd() ?? Data()
        let request = try decoder.decode(Layer2BatchRequest.self, from: inputData)

        var dbManagers: [String: DatabaseManager] = [:]
        var results: [Layer2TaskResult] = []
        results.reserveCapacity(request.tasks.count)

        for task in request.tasks {
            let dbPath = URL(fileURLWithPath: request.dbDir, isDirectory: true).appendingPathComponent(task.dbName).path
            let db: DatabaseManager
            if let existing = dbManagers[dbPath] {
                db = existing
            } else {
                db = try DatabaseManager(path: dbPath)
                dbManagers[dbPath] = db
            }

            let parseResult = KoolearnCaptureParser.parseWithDiagnostics(payloadData: Data(task.payloadJson.utf8))
            var draftKind = "snapshot"
            var resolvedFp = parseResult.outerFingerprint
            var objectiveSummary: ObjectiveDraftSummary?
            var writingSummary: WritingDraftSummary?
            var speakingSummary: SpeakingDraftSummary?
            var snapshotSummary: SnapshotDraftSummary?

            switch parseResult.draft {
            case .objectiveTest(let obj):
                draftKind = "objective"
                if !obj.captureFingerprint.isEmpty { resolvedFp = obj.captureFingerprint }
                objectiveSummary = ObjectiveDraftSummary(
                    skill: obj.skill.rawValue,
                    testName: obj.testName,
                    captureFingerprint: obj.captureFingerprint,
                    sourceUrl: obj.sourceUrl,
                    rawScore: obj.rawScore,
                    totalQuestions: obj.totalQuestions,
                    bandScore: obj.bandScore,
                    questionCount: obj.items.count,
                    qNums: obj.items.map(\.qNum),
                    distinctParts: Set(obj.items.map(\.part)).filter { $0 > 0 }.sorted(),
                    questionTypes: Set(obj.items.map(\.questionType).filter { !$0.isEmpty }).sorted(),
                    explanationCount: obj.items.filter {
                        !$0.officialExplanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }.count,
                    materialCount: obj.materials.count,
                    materials: obj.materials.map { mat in
                        ObjectiveMaterialSummary(
                            part: mat.part, title: mat.title,
                            contentBlockCount: mat.contentBlocks.count,
                            questionGroupCount: mat.questionGroups.count,
                            audioUrl: mat.audioUrl,
                            imageUrls: mat.questionGroups.flatMap { $0.imageUrls ?? [] }
                        )
                    }
                )
            case .writing(let wr):
                draftKind = "writing"
                if !wr.captureFingerprint.isEmpty { resolvedFp = wr.captureFingerprint }
                let paragraphs = wr.essayText
                    .components(separatedBy: "\n\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                writingSummary = WritingDraftSummary(
                    taskType: wr.taskType.rawValue, testName: wr.testName,
                    captureFingerprint: wr.captureFingerprint, sourceUrl: wr.sourceUrl,
                    promptLength: wr.promptText.count, essayLength: wr.essayText.count,
                    wordCount: wr.wordCount, paragraphCount: paragraphs.count,
                    imageUrl: wr.imageUrl, extraImageUrls: wr.extraImageUrls,
                    essayText: wr.essayText, promptText: wr.promptText
                )
            case .speaking(let sp):
                draftKind = "speaking"
                if !sp.captureFingerprint.isEmpty { resolvedFp = sp.captureFingerprint }
                speakingSummary = SpeakingDraftSummary(
                    topicTitle: sp.topicTitle, partScope: sp.partScope, practicedDate: sp.practicedDate,
                    captureFingerprint: sp.captureFingerprint, sourceUrl: sp.sourceUrl,
                    questionCount: sp.questions.count, recordedQuestionCount: sp.recordedQuestionCount,
                    promptAudioCount: sp.questions.filter(\.hasQuestionAudio).count,
                    questions: sp.questions.map {
                        SpeakingQuestionSummary(
                            part: $0.part, turnOrder: $0.turnOrder, sourceQuestionKey: $0.sourceQuestionKey,
                            examinerQuestion: $0.examinerQuestion, questionAudioUrl: $0.questionAudioUrl,
                            userAudioUrl: $0.userAudioUrl
                        )
                    }
                )
            case .snapshot(let snap):
                snapshotSummary = SnapshotDraftSummary(
                    sourceUrl: snap.sourceUrl, pageTitle: snap.pageTitle,
                    skillHint: snap.skillHint, status: snap.status.rawValue
                )
            }

            let richnessBefore = resolvedFp.isEmpty ? nil : (try? db.fetchPersistedCaptureRichness(forFingerprint: resolvedFp, fallbackDraft: parseResult.draft))
            let audit = CaptureQualityAuditor.audit(
                draft: parseResult.draft,
                richnessBefore: richnessBefore?.detailScore,
                failedMediaDownloads: 0,
                attachmentStore: db.attachmentStore,
                checkLocalMediaCache: task.checkLocalMediaCache ?? false
            )

            let shouldPersist = task.persist ?? true
            var savedId: Int64?
            var dbError: String?
            var dbMs = 0.0
            if shouldPersist {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                do {
                    savedId = try db.saveCaptureDraft(parseResult.draft, allowClearGuessed: task.allowClearGuessed ?? false)
                } catch {
                    dbError = String(describing: error)
                }
                dbMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
            }

            let richnessAfter = resolvedFp.isEmpty ? nil : (try? db.fetchPersistedCaptureRichness(forFingerprint: resolvedFp, fallbackDraft: parseResult.draft))
            let dbSummary = inspectDatabase(
                at: dbPath, persisted: shouldPersist && dbError == nil && savedId != nil,
                savedId: savedId, dbError: dbError, richnessBefore: richnessBefore, richnessAfter: richnessAfter
            )

            results.append(Layer2TaskResult(
                taskId: task.taskId, dbName: task.dbName, draftKind: draftKind,
                sourceUrl: parseResult.sourceUrl, pageKind: parseResult.pageKind,
                outerFingerprint: parseResult.outerFingerprint, resolvedFingerprint: resolvedFp,
                parseMs: parseResult.parseMs, dbMs: dbMs,
                errorCode: parseResult.errorCode, errorDetail: parseResult.errorDetail,
                diagnostics: parseResult.diagnostics, bridgeTelemetry: parseResult.bridgeTelemetry,
                audit: audit, objective: objectiveSummary, writing: writingSummary,
                speaking: speakingSummary, snapshot: snapshotSummary, dbSummary: dbSummary
            ))
        }

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let outputData = try encoder.encode(Layer2BatchResponse(results: results))
        try FileHandle.standardOutput.write(contentsOf: outputData)
    }
}
