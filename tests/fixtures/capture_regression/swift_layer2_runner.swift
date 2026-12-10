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

    private enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case dbName = "db_name"
        case payloadJson = "payload_json"
        case persist
        case allowClearGuessed = "allow_clear_guessed"
        case checkLocalMediaCache = "check_local_media_cache"
    }
}

struct Layer2BatchRequest: Decodable {
    let dbDir: String
    let tasks: [Layer2TaskInput]

    private enum CodingKeys: String, CodingKey {
        case dbDir = "db_dir"
        case tasks
    }
}

struct ObjectiveMaterialSummary: Encodable {
    let part: Int
    let title: String
    let contentBlockCount: Int
    let questionGroupCount: Int
    let audioUrl: String
    let imageUrls: [String]

    private enum CodingKeys: String, CodingKey {
        case part
        case title
        case contentBlockCount = "content_block_count"
        case questionGroupCount = "question_group_count"
        case audioUrl = "audio_url"
        case imageUrls = "image_urls"
    }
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
    let transcriptExcerptCount: Int
    let materialCount: Int
    let materials: [ObjectiveMaterialSummary]

    private enum CodingKeys: String, CodingKey {
        case skill
        case testName = "test_name"
        case captureFingerprint = "capture_fingerprint"
        case sourceUrl = "source_url"
        case rawScore = "raw_score"
        case totalQuestions = "total_questions"
        case bandScore = "band_score"
        case questionCount = "question_count"
        case qNums = "q_nums"
        case distinctParts = "distinct_parts"
        case questionTypes = "question_types"
        case explanationCount = "explanation_count"
        case transcriptExcerptCount = "transcript_excerpt_count"
        case materialCount = "material_count"
        case materials
    }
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

    private enum CodingKeys: String, CodingKey {
        case taskType = "task_type"
        case testName = "test_name"
        case captureFingerprint = "capture_fingerprint"
        case sourceUrl = "source_url"
        case promptLength = "prompt_length"
        case essayLength = "essay_length"
        case wordCount = "word_count"
        case paragraphCount = "paragraph_count"
        case imageUrl = "image_url"
        case extraImageUrls = "extra_image_urls"
        case essayText = "essay_text"
        case promptText = "prompt_text"
    }
}

struct SpeakingQuestionSummary: Encodable {
    let part: Int
    let turnOrder: Int
    let sourceQuestionKey: String
    let examinerQuestion: String
    let questionAudioUrl: String
    let userAudioUrl: String

    private enum CodingKeys: String, CodingKey {
        case part
        case turnOrder = "turn_order"
        case sourceQuestionKey = "source_question_key"
        case examinerQuestion = "examiner_question"
        case questionAudioUrl = "question_audio_url"
        case userAudioUrl = "user_audio_url"
    }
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

    private enum CodingKeys: String, CodingKey {
        case topicTitle = "topic_title"
        case partScope = "part_scope"
        case practicedDate = "practiced_date"
        case captureFingerprint = "capture_fingerprint"
        case sourceUrl = "source_url"
        case questionCount = "question_count"
        case recordedQuestionCount = "recorded_question_count"
        case promptAudioCount = "prompt_audio_count"
        case questions
    }
}

struct SnapshotDraftSummary: Encodable {
    let sourceUrl: String
    let pageTitle: String
    let skillHint: String
    let status: String

    private enum CodingKeys: String, CodingKey {
        case sourceUrl = "source_url"
        case pageTitle = "page_title"
        case skillHint = "skill_hint"
        case status
    }
}

struct DBPracticeLogRow: Encodable {
    let id: Int64
    let skill: String
    let testName: String
    let rawScore: Int?
    let totalQuestions: Int
    let captureFingerprint: String
    let sourceUrl: String
    let questionItemCount: Int
    let materialCount: Int

    private enum CodingKeys: String, CodingKey {
        case id
        case skill
        case testName = "test_name"
        case rawScore = "raw_score"
        case totalQuestions = "total_questions"
        case captureFingerprint = "capture_fingerprint"
        case sourceUrl = "source_url"
        case questionItemCount = "question_item_count"
        case materialCount = "material_count"
    }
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

    private enum CodingKeys: String, CodingKey {
        case persisted
        case savedId = "saved_id"
        case dbError = "db_error"
        case integrityOk = "integrity_ok"
        case foreignKeysOk = "foreign_keys_ok"
        case practiceLogCount = "practice_log_count"
        case questionItemCount = "question_item_count"
        case practiceMaterialCount = "practice_material_count"
        case writingSubmissionCount = "writing_submission_count"
        case speakingSessionCount = "speaking_session_count"
        case speakingTurnCount = "speaking_turn_count"
        case rawCaptureCount = "raw_capture_count"
        case richnessBeforeTier = "richness_before_tier"
        case richnessBeforeScore = "richness_before_score"
        case richnessAfterTier = "richness_after_tier"
        case richnessAfterScore = "richness_after_score"
        case practiceLogs = "practice_logs"
    }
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

    private enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case dbName = "db_name"
        case draftKind = "draft_kind"
        case sourceUrl = "source_url"
        case pageKind = "page_kind"
        case outerFingerprint = "outer_fingerprint"
        case resolvedFingerprint = "resolved_fingerprint"
        case parseMs = "parse_ms"
        case dbMs = "db_ms"
        case errorCode = "error_code"
        case errorDetail = "error_detail"
        case diagnostics
        case bridgeTelemetry = "bridge_telemetry"
        case audit
        case objective
        case writing
        case speaking
        case snapshot
        case dbSummary = "db_summary"
    }
}

struct Layer2BatchResponse: Encodable {
    let results: [Layer2TaskResult]
}

func querySingleInt(_ db: OpaquePointer?, sql: String) -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    if sqlite3_step(stmt) == SQLITE_ROW {
        return Int(sqlite3_column_int64(stmt, 0))
    }
    return 0
}

func querySingleString(_ db: OpaquePointer?, sql: String) -> String {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return "" }
    defer { sqlite3_finalize(stmt) }
    if sqlite3_step(stmt) == SQLITE_ROW, let cstr = sqlite3_column_text(stmt, 0) {
        return String(cString: cstr)
    }
    return ""
}

func queryRowCount(_ db: OpaquePointer?, sql: String) -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    var count = 0
    while sqlite3_step(stmt) == SQLITE_ROW {
        count += 1
    }
    return count
}

func columnString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
    guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
    return String(cString: cstr)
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
            persisted: persisted,
            savedId: savedId,
            dbError: dbError ?? "Failed to open SQLite DB for read-only inspection",
            integrityOk: false,
            foreignKeysOk: false,
            practiceLogCount: 0,
            questionItemCount: 0,
            practiceMaterialCount: 0,
            writingSubmissionCount: 0,
            speakingSessionCount: 0,
            speakingTurnCount: 0,
            rawCaptureCount: 0,
            richnessBeforeTier: richnessBefore?.tier,
            richnessBeforeScore: richnessBefore?.detailScore,
            richnessAfterTier: richnessAfter?.tier,
            richnessAfterScore: richnessAfter?.detailScore,
            practiceLogs: []
        )
    }
    defer { sqlite3_close(conn) }

    let integrity = querySingleString(conn, sql: "PRAGMA integrity_check;").lowercased() == "ok"
    let fkErrors = queryRowCount(conn, sql: "PRAGMA foreign_key_check;")
    let practiceLogCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM practice_logs;")
    let questionItemCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM question_items;")
    let practiceMaterialCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM practice_materials;")
    let writingSubmissionCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM writing_submissions;")
    let speakingSessionCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM speaking_sessions;")
    let speakingTurnCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM speaking_turns;")
    let rawCaptureCount = querySingleInt(conn, sql: "SELECT COUNT(*) FROM raw_captures;")

    var logRows: [DBPracticeLogRow] = []
    let logsSQL = """
    SELECT
        pl.id,
        pl.skill,
        pl.test_name,
        pl.raw_score,
        pl.total_questions,
        COALESCE(pl.capture_fingerprint, ''),
        COALESCE(pl.source_url, ''),
        (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id),
        (SELECT COUNT(*) FROM practice_materials pm WHERE pm.log_id = pl.id)
    FROM practice_logs pl
    ORDER BY pl.id ASC;
    """
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(conn, logsSQL, -1, &stmt, nil) == SQLITE_OK {
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let skill = columnString(stmt, 1)
            let testName = columnString(stmt, 2)
            let rawScore: Int? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3))
            let totalQ = Int(sqlite3_column_int64(stmt, 4))
            let fp = columnString(stmt, 5)
            let url = columnString(stmt, 6)
            let qiCount = Int(sqlite3_column_int64(stmt, 7))
            let pmCount = Int(sqlite3_column_int64(stmt, 8))
            logRows.append(
                DBPracticeLogRow(
                    id: id,
                    skill: skill,
                    testName: testName,
                    rawScore: rawScore,
                    totalQuestions: totalQ,
                    captureFingerprint: fp,
                    sourceUrl: url,
                    questionItemCount: qiCount,
                    materialCount: pmCount
                )
            )
        }
    }

    return DBInspectionSummary(
        persisted: persisted,
        savedId: savedId,
        dbError: dbError,
        integrityOk: integrity,
        foreignKeysOk: fkErrors == 0,
        practiceLogCount: practiceLogCount,
        questionItemCount: questionItemCount,
        practiceMaterialCount: practiceMaterialCount,
        writingSubmissionCount: writingSubmissionCount,
        speakingSessionCount: speakingSessionCount,
        speakingTurnCount: speakingTurnCount,
        rawCaptureCount: rawCaptureCount,
        richnessBeforeTier: richnessBefore?.tier,
        richnessBeforeScore: richnessBefore?.detailScore,
        richnessAfterTier: richnessAfter?.tier,
        richnessAfterScore: richnessAfter?.detailScore,
        practiceLogs: logRows
    )
}

@main
struct CaptureBenchmarkLayer2Runner {
    static func main() throws {
        let stdinData = FileHandle.standardInput.readDataToEndOfFile()
        let decoder = JSONDecoder()
        let request = try decoder.decode(Layer2BatchRequest.self, from: stdinData)

        var dbManagers: [String: DatabaseManager] = [:]
        var results: [Layer2TaskResult] = []
        results.reserveCapacity(request.tasks.count)

        for task in request.tasks {
            let dbPath = URL(fileURLWithPath: request.dbDir, isDirectory: true)
                .appendingPathComponent(task.dbName)
                .path
            let db: DatabaseManager
            if let existing = dbManagers[dbPath] {
                db = existing
            } else {
                let opened = try DatabaseManager(path: dbPath)
                dbManagers[dbPath] = opened
                db = opened
            }

            let payloadData = Data(task.payloadJson.utf8)
            let parseResult = KoolearnCaptureParser.parseWithDiagnostics(payloadData: payloadData)

            var draftKind = "snapshot"
            var resolvedFp = parseResult.outerFingerprint
            var objectiveSummary: ObjectiveDraftSummary? = nil
            var writingSummary: WritingDraftSummary? = nil
            var speakingSummary: SpeakingDraftSummary? = nil
            var snapshotSummary: SnapshotDraftSummary? = nil

            switch parseResult.draft {
            case .objectiveTest(let obj):
                draftKind = "objective"
                if !obj.captureFingerprint.isEmpty { resolvedFp = obj.captureFingerprint }
                let distinctParts = Set(obj.items.map(\.part)).filter { $0 > 0 }.sorted()
                let qTypes = Set(obj.items.map(\.questionType).filter { !$0.isEmpty }).sorted()
                let explCount = obj.items.filter { !$0.officialExplanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
                let transCount = obj.items.filter { !$0.transcriptExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
                let matSummaries = obj.materials.map { mat in
                    let groupImages = mat.questionGroups.flatMap { $0.imageUrls ?? [] }
                    return ObjectiveMaterialSummary(
                        part: mat.part,
                        title: mat.title,
                        contentBlockCount: mat.contentBlocks.count,
                        questionGroupCount: mat.questionGroups.count,
                        audioUrl: mat.audioUrl,
                        imageUrls: groupImages
                    )
                }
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
                    distinctParts: distinctParts,
                    questionTypes: qTypes,
                    explanationCount: explCount,
                    transcriptExcerptCount: transCount,
                    materialCount: obj.materials.count,
                    materials: matSummaries
                )
            case .writing(let wr):
                draftKind = "writing"
                if !wr.captureFingerprint.isEmpty { resolvedFp = wr.captureFingerprint }
                let paragraphs = wr.essayText
                    .components(separatedBy: "\n\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                writingSummary = WritingDraftSummary(
                    taskType: wr.taskType.rawValue,
                    testName: wr.testName,
                    captureFingerprint: wr.captureFingerprint,
                    sourceUrl: wr.sourceUrl,
                    promptLength: wr.promptText.count,
                    essayLength: wr.essayText.count,
                    wordCount: wr.wordCount,
                    paragraphCount: paragraphs.count,
                    imageUrl: wr.imageUrl,
                    extraImageUrls: wr.extraImageUrls,
                    essayText: wr.essayText,
                    promptText: wr.promptText
                )
            case .speaking(let sp):
                draftKind = "speaking"
                if !sp.captureFingerprint.isEmpty { resolvedFp = sp.captureFingerprint }
                let qSummaries = sp.questions.map { q in
                    SpeakingQuestionSummary(
                        part: q.part,
                        turnOrder: q.turnOrder,
                        sourceQuestionKey: q.sourceQuestionKey,
                        examinerQuestion: q.examinerQuestion,
                        questionAudioUrl: q.questionAudioUrl,
                        userAudioUrl: q.userAudioUrl
                    )
                }
                speakingSummary = SpeakingDraftSummary(
                    topicTitle: sp.topicTitle,
                    partScope: sp.partScope,
                    practicedDate: sp.practicedDate,
                    captureFingerprint: sp.captureFingerprint,
                    sourceUrl: sp.sourceUrl,
                    questionCount: sp.questions.count,
                    recordedQuestionCount: sp.recordedQuestionCount,
                    promptAudioCount: sp.questions.filter(\.hasQuestionAudio).count,
                    questions: qSummaries
                )
            case .snapshot(let snap):
                draftKind = "snapshot"
                snapshotSummary = SnapshotDraftSummary(
                    sourceUrl: snap.sourceUrl,
                    pageTitle: snap.pageTitle,
                    skillHint: snap.skillHint,
                    status: snap.status.rawValue
                )
            }

            let richnessBefore: PersistedCaptureRichness? = resolvedFp.isEmpty
                ? nil
                : (try? db.fetchPersistedCaptureRichness(forFingerprint: resolvedFp))

            let audit = CaptureQualityAuditor.audit(
                draft: parseResult.draft,
                richnessBefore: richnessBefore?.detailScore,
                failedMediaDownloads: 0,
                attachmentStore: db.attachmentStore,
                checkLocalMediaCache: task.checkLocalMediaCache ?? false
            )

            let shouldPersist = task.persist ?? true
            var savedId: Int64? = nil
            var dbError: String? = nil
            var dbMs: Double = 0.0

            if shouldPersist {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                do {
                    savedId = try db.saveCaptureDraft(
                        parseResult.draft,
                        allowClearGuessed: task.allowClearGuessed ?? false
                    )
                } catch {
                    dbError = String(describing: error)
                }
                let t1 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                dbMs = Double(t1 &- t0) / 1_000_000.0
            }

            let richnessAfter: PersistedCaptureRichness? = resolvedFp.isEmpty
                ? nil
                : (try? db.fetchPersistedCaptureRichness(forFingerprint: resolvedFp))

            let dbSummary = inspectDatabase(
                at: dbPath,
                persisted: shouldPersist && dbError == nil && savedId != nil,
                savedId: savedId,
                dbError: dbError,
                richnessBefore: richnessBefore,
                richnessAfter: richnessAfter
            )

            results.append(
                Layer2TaskResult(
                    taskId: task.taskId,
                    dbName: task.dbName,
                    draftKind: draftKind,
                    sourceUrl: parseResult.sourceUrl,
                    pageKind: parseResult.pageKind,
                    outerFingerprint: parseResult.outerFingerprint,
                    resolvedFingerprint: resolvedFp,
                    parseMs: parseResult.parseMs,
                    dbMs: dbMs,
                    errorCode: parseResult.errorCode,
                    errorDetail: parseResult.errorDetail,
                    diagnostics: parseResult.diagnostics,
                    bridgeTelemetry: parseResult.bridgeTelemetry,
                    audit: audit,
                    objective: objectiveSummary,
                    writing: writingSummary,
                    speaking: speakingSummary,
                    snapshot: snapshotSummary,
                    dbSummary: dbSummary
                )
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let outData = try encoder.encode(Layer2BatchResponse(results: results))
        FileHandle.standardOutput.write(outData)
    }
}
