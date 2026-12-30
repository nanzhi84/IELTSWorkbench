import AVFoundation
import CoreMedia
import Foundation
import IELTSData
import IELTSWeb
import os
import SQLite3

private enum CLIError: Error, LocalizedError {
    case missingSubcommand, unknownSubcommand(String), emptyInput, invalidArgument(String)
    case strictAlignmentFailed(message: String, alignmentErrors: [String], targetType: String?, recordId: Int64?)

    var errorDescription: String? {
        switch self {
        case .missingSubcommand:
            return "Usage: ielts-cli <subcommand> [flags] (run 'ielts-cli --help' for JSON command catalog)"
        case .unknownSubcommand(let cmd): return "Unknown subcommand: \(cmd)"
        case .emptyInput: return "Expected JSON payload on stdin."
        case .invalidArgument(let message): return message
        case .strictAlignmentFailed(let message, _, _, _): return message
        }
    }
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private enum JSONVal: Encodable, ExpressibleByDictionaryLiteral {
    case null, object([String: JSONVal]), raw(any Encodable)

    init(dictionaryLiteral elements: (String, JSONVal)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .object(let dict):
            var c = encoder.container(keyedBy: AnyCodingKey.self)
            for (k, v) in dict { try c.encode(v, forKey: AnyCodingKey(k)) }
        case .raw(let v):
            try v.encode(to: encoder)
        }
    }
}

private func j<T: Encodable>(_ v: T) -> JSONVal { .raw(v) }
private func jo<T: Encodable>(_ v: T?) -> JSONVal { v.map(JSONVal.raw) ?? .null }

private struct JSONInput {
    let raw: [String: Any]

    static func fromStdin() throws -> JSONInput { try parse(try readStdinData()) }
    static func fromOptionalStdin() throws -> JSONInput? {
        let data = try readOptionalStdinData()
        guard !data.isEmpty, !(String(data: data, encoding: .utf8).map { trim($0).isEmpty } ?? false) else { return nil }
        return try parse(data)
    }
    static func parse(_ data: Data) throws -> JSONInput {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIError.invalidArgument("Expected JSON object payload.")
        }
        return JSONInput(raw: obj)
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    private static func num(_ v: Any?) -> NSNumber? { (v as? NSNumber).flatMap { isBool($0) ? nil : $0 } }
    private func missing(_ k: String) -> CLIError { .invalidArgument("Missing or invalid field '\(k)'") }
    private func req<T>(_ k: String, _ value: T?) throws -> T {
        guard let v = value else { throw missing(k) }
        return v
    }

    func str(_ k: String) -> String? { raw[k] as? String }
    func nonEmptyStr(_ k: String) -> String? { str(k).map(trim).flatMap { $0.isEmpty ? nil : $0 } }
    func reqStr(_ k: String) throws -> String { try req(k, str(k)) }
    func bool(_ k: String) -> Bool? { (raw[k] as? NSNumber).flatMap { Self.isBool($0) ? $0.boolValue : nil } }
    func reqBool(_ k: String) throws -> Bool { try req(k, bool(k)) }
    func dbl(_ k: String) -> Double? { Self.num(raw[k])?.doubleValue }
    func reqDbl(_ k: String) throws -> Double { try req(k, dbl(k)) }
    func int64(_ k: String) -> Int64? { Self.num(raw[k]).flatMap { $0.doubleValue.rounded() == $0.doubleValue ? $0.int64Value : nil } }
    func uint64(_ k: String) -> UInt64? { Self.num(raw[k])?.uint64Value }
    func reqInt64(_ k: String) throws -> Int64 { try req(k, int64(k)) }
    func int(_ k: String) -> Int? { int64(k).flatMap(Int.init(exactly:)) }
    func reqInt(_ k: String) throws -> Int { try req(k, int(k)) }
    func strings(_ k: String) -> [String] { raw[k] as? [String] ?? [] }
    func doubles(_ k: String) -> [Double]? {
        guard let arr = raw[k] as? [Any] else { return nil }
        let out = arr.compactMap { Self.num($0)?.doubleValue }
        return out.count == arr.count ? out : nil
    }
    func reqDoubles(_ k: String) throws -> [Double] { try req(k, doubles(k)) }
    func dict(_ k: String) -> JSONInput? { (raw[k] as? [String: Any]).map(JSONInput.init(raw:)) }
    func dicts(_ k: String) -> [JSONInput] { (raw[k] as? [[String: Any]] ?? []).map(JSONInput.init(raw:)) }

    func decodeArray<T: Decodable>(_ type: T.Type, forKey k: String) throws -> [T] {
        guard let arr = raw[k], !(arr is NSNull) else { return [] }
        guard let list = arr as? [Any] else { throw missing(k) }
        return try cliJSONDecoder.decode([T].self, from: try JSONSerialization.data(withJSONObject: list))
    }

    func priority(_ k: String) throws -> StudyClipPriority? {
        guard let v = raw[k], !(v is NSNull) else { return nil }
        if let p = int(k).flatMap(StudyClipPriority.init(rawValue:)) ?? (v as? String).flatMap(StudyClipPriority.parse) { return p }
        throw CLIError.invalidArgument("Unsupported priority value for '\(k)'")
    }

    func priorityFilter(_ k: String) throws -> ClipPriorityFilter? {
        guard let v = raw[k], !(v is NSNull) else { return nil }
        if let p = int(k).flatMap(StudyClipPriority.init(rawValue:)) { return ClipPriorityFilter(rawValue: p.code) }
        if let s = v as? String {
            let t = trim(s)
            return t.isEmpty ? nil : try parseEnum(t, ClipPriorityFilter.parse, label: "priority filter")
        }
        throw CLIError.invalidArgument("Unsupported priority filter value")
    }
}

fileprivate extension Duration {
    var elapsedMillisecondsInt: Int {
        guard self > .zero else { return 0 }
        let c = components
        return Int(c.seconds * 1_000 + c.attoseconds / 1_000_000_000_000_000)
    }

    var elapsedMicrosecondsDouble: Double {
        guard self > .zero else { return 0.0 }
        let c = components
        return Double(c.seconds) * 1_000_000.0 + Double(c.attoseconds) * 1e-12
    }
}

private struct CLIExecutionContext {
    var subcommand: String = "<missing>"
    var startedAt: ContinuousClock.Instant = ContinuousClock().now
    var failureRecorded: Bool = false

    func elapsedMs() -> Int {
        startedAt.duration(to: ContinuousClock().now).elapsedMillisecondsInt
    }

    mutating func reset() {
        subcommand = "<missing>"
        startedAt = ContinuousClock().now
        failureRecorded = false
    }
}

private var cliContext = CLIExecutionContext()

private struct CLIFlags {
    private var values: [String: String] = [:]
    private var bools: Set<String> = []
    var positionals: [String] = []

    static func parse(
        args: [String], subcommand: String,
        valueFlags: Set<String> = [], boolFlags: Set<String> = [], allowPositional: Bool = false
    ) throws -> CLIFlags {
        var parsed = CLIFlags()
        var idx = 2
        while idx < args.count {
            let token = args[idx]
            if token.hasPrefix("--") {
                let body = String(token.dropFirst(2))
                if let eq = body.firstIndex(of: "="), valueFlags.contains(String(body[..<eq])) {
                    parsed.values[String(body[..<eq])] = String(body[body.index(after: eq)...])
                } else if boolFlags.contains(body) {
                    parsed.bools.insert(body)
                } else if valueFlags.contains(body) {
                    guard idx + 1 < args.count else { throw CLIError.invalidArgument("Missing value for --\(body)") }
                    parsed.values[body] = args[idx + 1]
                    idx += 1
                } else {
                    throw CLIError.invalidArgument("Unknown argument for \(subcommand): '\(token)'")
                }
            } else if allowPositional {
                parsed.positionals.append(token)
            } else {
                throw CLIError.invalidArgument("Unknown argument for \(subcommand): '\(token)'")
            }
            idx += 1
        }
        return parsed
    }

    static let obsWindowFlags: Set<String> = ["db", "since", "until", "session-id"]

    func str(_ key: String) -> String? { values[key] }
    func flag(_ key: String) -> Bool { bools.contains(key) }
    func openDB(readOnly: Bool = false, fallbackPath: String? = nil) throws -> DatabaseManager {
        try DatabaseManager(path: expandOptionalPath(str("db") ?? fallbackPath), readOnly: readOnly)
    }
    func enumFlag<E: RawRepresentable & CaseIterable>(_ key: String, as _: E.Type) throws -> String? where E.RawValue == String {
        guard let raw = values[key] else { return nil }
        let norm = trim(raw).lowercased()
        guard !norm.isEmpty, let parsed = E(rawValue: norm) else {
            let allowed = E.allCases.map(\.rawValue).joined(separator: ", ")
            throw CLIError.invalidArgument("Invalid --\(key) '\(raw)'. Allowed values: \(allowed)")
        }
        return parsed.rawValue
    }
    func num<T: FixedWidthInteger>(_ key: String, as _: T.Type, min minVal: T? = nil) throws -> T? {
        guard let raw = values[key] else { return nil }
        guard let v = T(raw), minVal.map({ v >= $0 }) ?? true else {
            throw CLIError.invalidArgument("Invalid value for --\(key): '\(raw)'")
        }
        return v
    }
    func int(_ key: String, min minVal: Int? = nil) throws -> Int? { try num(key, as: Int.self, min: minVal) }
    func int64(_ key: String) throws -> Int64? { try num(key, as: Int64.self) }

    func parsedIdOrPositional(subcommand: String) throws -> Int64? {
        var id = try int64("id")
        for token in positionals {
            if id == nil, let v = Int64(token) { id = v }
            else { throw CLIError.invalidArgument("Unknown argument for \(subcommand): '\(token)'") }
        }
        return id
    }
    func parsedPriority() throws -> StudyClipPriority? {
        try str("priority").map {
            guard let v = StudyClipPriority.parse($0) else {
                throw CLIError.invalidArgument("Invalid value for --priority: '\($0)' (expected 0|1|2|3|unrated|low|medium|high)")
            }
            return v
        }
    }
}

private let cliJSONEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    return e
}()
private let cliJSONDecoder = JSONDecoder()

private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
private func expandOptionalPath(_ raw: String?) -> String? {
    guard let t = raw.map(trim), !t.isEmpty else { return nil }
    return (t as NSString).expandingTildeInPath
}
private func roundScale(_ v: Double, scale: Double = 10_000.0) -> Double {
    v.isFinite ? (v * scale).rounded() / scale : 0.0
}
private func anyToJSONVal(_ value: Any) -> JSONVal {
    if value is NSNull { return .null }
    if let s = value as? String { return j(s) }
    if let n = value as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return j(n.boolValue) }
        let code = String(cString: n.objCType)
        if code == "d" || code == "f" { return j(n.doubleValue) }
        return n.doubleValue < 0 ? j(n.int64Value) : j(n.uint64Value)
    }
    if let arr = value as? [Any] { return j(arr.map(anyToJSONVal)) }
    if let dict = value as? [String: Any] {
        var out: [String: JSONVal] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict { out[k] = anyToJSONVal(v) }
        return .object(out)
    }
    return j(String(describing: value))
}
private func readOptionalStdinData() throws -> Data { try FileHandle.standardInput.readToEnd() ?? Data() }
private func readStdinData() throws -> Data {
    let data = try readOptionalStdinData()
    guard !data.isEmpty else { throw CLIError.emptyInput }
    return data
}
private func readInputData(file: String?) throws -> Data {
    if let file { return try Data(contentsOf: URL(filePath: (file as NSString).expandingTildeInPath, directoryHint: .notDirectory)) }
    return try readStdinData()
}
private func writeJSON<T: Encodable>(_ value: T) throws {
    var data = try cliJSONEncoder.encode(value)
    data.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: data)
}
private func writeObj(_ dict: [String: JSONVal]) throws { try writeJSON(JSONVal.object(dict)) }
private func writeClip(_ clip: StudyClip) throws { try writeObj(["clip": j(clip)]) }

private func parseEnum<T>(_ raw: String, _ parse: (String) -> T?, label: String) throws -> T {
    guard let v = parse(raw) else { throw CLIError.invalidArgument("Unsupported \(label) '\(raw)'") }
    return v
}
private func parseSkill(_ raw: String) throws -> Skill {
    try parseEnum(trim(raw).lowercased(), Skill.init(rawValue:), label: "skill")
}
private func parseOptionalSkill(_ raw: String?) throws -> Skill? {
    guard let t = raw.map(trim), !t.isEmpty else { return nil }
    return try parseSkill(t)
}
private func parseOptionalNow(_ raw: String?) throws -> Date {
    guard let raw else { return Date() }
    guard let parsed = StudyClipConsolidationEngine.parseLocalTimestamp(raw) else {
        throw CLIError.invalidArgument("Invalid timestamp for now: '\(raw)'")
    }
    return parsed
}

private final class SendableBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

private func runAsyncSync<T: Sendable>(
    timeout: DispatchTime = .distantFuture, _ work: @escaping @Sendable () async -> T
) -> T? {
    let sem = DispatchSemaphore(value: 0)
    let box = SendableBox<T?>(nil)
    Task.detached(priority: .userInitiated) {
        box.value = await work()
        sem.signal()
    }
    _ = sem.wait(timeout: timeout)
    return box.value
}

private func runAsyncThrowingSync<T: Sendable>(
    _ work: @escaping @Sendable () async throws -> T
) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = SendableBox<Result<T, Error>?>(nil)
    Task.detached(priority: .userInitiated) {
        do {
            box.value = .success(try await work())
        } catch {
            box.value = .failure(error)
        }
        sem.signal()
    }
    sem.wait()
    guard let result = box.value else {
        throw CLIError.invalidArgument("Async operation completed without a result.")
    }
    return try result.get()
}

private func diagnosticsJSON(_ d: DashboardDiagnostics) -> JSONVal {
    func errArr(_ list: [ErrorTypeStat]) -> JSONVal {
        j(list.map {
            ["error_type": j($0.errorType), "display_name": j($0.displayName),
             "short_name": j($0.shortName), "count": j($0.count), "percentage": j($0.ratio)] as JSONVal
        })
    }
    func partArr(_ list: [PartAccuracyStat]) -> JSONVal {
        j(list.map {
            ["part": j($0.part), "label": j($0.label), "correct": j($0.correctCount),
             "total": j($0.totalCount), "accuracy": j($0.accuracy)] as JSONVal
        })
    }
    return [
        "weakest_skill": j(d.weakestSkill.rawValue),
        "listening_errors": errArr(d.listeningErrors), "listening_parts": partArr(d.listeningParts),
        "reading_errors": errArr(d.readingErrors), "reading_passages": partArr(d.readingPassages),
        "writing_criteria": j(d.writingCriteria), "writing_tasks": j(d.writingTasks),
        "speaking_criteria": j(d.speakingCriteria), "recent_speaking": j(d.recentSpeaking),
    ]
}

private func writingInspectInfo(_ sub: WritingSubmission) -> (json: JSONVal, hasReview: Bool, source: String, errors: [String]) {
    let decoded = sub.decodedReview
    let source = decoded != nil ? "structured" : "none"
    let errors = decoded?.validateAlignment(against: sub.essayText) ?? []
    let subJSON: JSONVal = [
        "id": j(sub.id), "practiced_date": j(sub.practicedDate), "task_type": j(sub.taskType.rawValue),
        "primary_criterion_code": j(sub.taskType.primaryCriterionCode), "test_name": j(sub.testName),
        "status": j(sub.status.rawValue), "word_count": j(sub.wordCount), "duration_sec": j(sub.durationSec),
        "band_overall": jo(sub.bandOverall), "tr_score": jo(sub.trScore), "cc_score": jo(sub.ccScore),
        "lr_score": jo(sub.lrScore), "gra_score": jo(sub.graScore), "image_paths": j(sub.imagePaths),
        "is_mock": j(sub.isMock), "canonical_test_key": j(sub.canonicalTestKey),
        "canonical_unit_key": j(sub.canonicalUnitKey), "source_entity_id": j(sub.sourceEntityId),
        "attempt_status": j(sub.attemptStatus.rawValue),
    ]
    return ([
        "submission": subJSON, "has_review_json": j(decoded != nil), "review_source": j(source),
        "effective_review": jo(decoded), "alignment_errors": j(errors),
    ], decoded != nil, source, errors)
}

private func speakingInspectInfo(
    session: SpeakingSession, turns: [SpeakingTurn], store: AttachmentStore
) -> (json: JSONVal, hasReview: Bool, errors: [String]) {
    func putAudio(_ pfx: String, url: String?, local: String, dur: Double?, into obj: inout [String: JSONVal]) {
        let existing = store.existingFileURL(forRelativePath: local)
        if let url { obj["\(pfx)_url"] = j(url) }
        obj["\(pfx)_local_path"] = j(local)
        obj["\(pfx)_abs_path"] = jo((existing ?? store.resolveAbsoluteURL(forRelativePath: local))?.path(percentEncoded: false))
        obj["\(pfx)_exists"] = j(existing != nil)
        obj["\(pfx)_duration_sec"] = jo(dur)
    }

    let decoded = session.decodedReview
    let source = decoded != nil ? "structured" : "none"
    var allErrors: [String] = []
    let turnJSONs: [JSONVal] = turns.map { t in
        let dec = t.decodedAnalysis
        let errs = dec?.validateAlignment(against: t.userTranscript, modelAnswerText: t.modelAnswerText) ?? []
        allErrors.append(contentsOf: errs.map { "Turn #\(t.id) (P\(t.part) Q\(t.turnOrder)): \($0)" })
        var obj: [String: JSONVal] = [
            "id": j(t.id), "session_id": j(t.sessionId), "part": j(t.part), "turn_order": j(t.turnOrder),
            "source_question_key": j(t.sourceQuestionKey), "examiner_question": j(t.examinerQuestion),
            "user_transcript": j(t.userTranscript), "has_analysis_json": j(dec != nil),
            "analysis_source": j(dec != nil ? "structured" : "none"),
            "effective_analysis": jo(dec), "alignment_errors": j(errs), "model_answer_text": j(t.modelAnswerText),
            "needs_agy_review": j(t.needsAgyReview),
        ]
        putAudio("question_audio", url: t.questionAudioUrl, local: t.questionAudioLocalPath, dur: t.questionAudioDurationSec, into: &obj)
        putAudio("user_audio", url: t.userAudioUrl, local: t.userAudioLocalPath, dur: t.userAudioDurationSec, into: &obj)
        putAudio("model_answer_audio", url: nil, local: t.modelAnswerAudioLocalPath, dur: t.modelAnswerAudioDurationSec, into: &obj)
        return .object(obj)
    }
    let sessionJSON: JSONVal = [
        "id": j(session.id), "practiced_date": j(session.practicedDate), "topic_title": j(session.topicTitle),
        "part_scope": j(session.partScope), "status": j(session.status.rawValue),
        "band_overall": jo(session.bandOverall), "fc_score": jo(session.fcScore), "lr_score": jo(session.lrScore),
        "gra_score": jo(session.graScore), "p_score": jo(session.pScore),
        "capture_fingerprint": j(session.captureFingerprint), "source_url": j(session.sourceUrl),
        "canonical_test_key": j(session.canonicalTestKey), "canonical_unit_key": j(session.canonicalUnitKey),
        "source_entity_id": j(session.sourceEntityId), "attempt_status": j(session.attemptStatus.rawValue),
    ]
    return ([
        "session": sessionJSON, "has_review_json": j(decoded != nil), "review_source": j(source),
        "effective_review": jo(decoded), "turns": j(turnJSONs), "turn_count": j(turns.count),
        "recorded_turn_count": j(turns.filter(\.hasUserAudio).count),
        "pending_turn_count": j(turns.filter(\.needsAgyReview).count), "alignment_errors": j(allErrors),
    ], decoded != nil, allErrors)
}

private func probeLocalAudioDurationSeconds(
    at fileURL: URL,
    timeout: Duration = .seconds(5)
) async -> Double? {
    @Sendable func valid(_ s: Double) -> Double? { (s.isFinite && s > 0 && s < 86_400) ? (s * 100).rounded() / 100 : nil }
    if let f = try? AVAudioFile(forReading: fileURL),
       f.processingFormat.sampleRate.isFinite, f.processingFormat.sampleRate > 0, f.length > 0,
       let sec = valid(Double(f.length) / f.processingFormat.sampleRate)
    { return sec }

    return await withTaskGroup(of: Double?.self) { group in
        group.addTask {
            (try? await AVURLAsset(url: fileURL).load(.duration)).flatMap { valid(CMTimeGetSeconds($0)) }
        }
        group.addTask {
            try? await Task.sleep(for: timeout, clock: .suspending)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

@discardableResult
private func resolveExistingFileURL(
    _ rawPath: String, notFoundPrefix: String, requireReadableNonEmpty: Bool = false
) throws -> URL {
    let t = trim(rawPath), fm = FileManager.default
    guard !t.isEmpty else { throw CLIError.invalidArgument("\(notFoundPrefix) path must not be empty.") }
    let expanded = (t as NSString).expandingTildeInPath
    let url = URL(filePath: expanded, directoryHint: .notDirectory).standardizedFileURL
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir), !isDir.boolValue else {
        throw CLIError.invalidArgument("\(notFoundPrefix) not found: '\(expanded)'")
    }
    if requireReadableNonEmpty {
        guard fm.isReadableFile(atPath: url.path(percentEncoded: false)) else {
            throw CLIError.invalidArgument("\(notFoundPrefix) is not readable: '\(expanded)'")
        }
        if let size = (try? fm.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? NSNumber)?.int64Value, size <= 0 {
            throw CLIError.invalidArgument("\(notFoundPrefix) is empty: '\(expanded)'")
        }
    }
    return url
}

private func saveFileToStore(
    _ url: URL, kind: AttachmentKind, preferredExtension: String?, remoteURL: String?, store: AttachmentStore
) throws -> String {
    if let remote = remoteURL.map(trim), !remote.isEmpty {
        return try store.saveAndRecordCachedMedia(fromFileURL: url, kind: kind, preferredExtension: preferredExtension, remoteURL: remote)
    }
    return try store.saveAttachment(fromFileURL: url, kind: kind, preferredExtension: preferredExtension)
}

private struct AudioIngestor {
    enum SlotKind: Sendable {
        case questionAudio
        case userAudio
        case modelAnswerAudio

        var prefix: String {
            switch self {
            case .questionAudio: return "question_audio"
            case .userAudio: return "user_audio"
            case .modelAnswerAudio: return "model_answer_audio"
            }
        }
    }

    struct PreparedSlot: Sendable {
        let turnIndex: Int
        let slot: SlotKind
        let sourceKey: String
        let sourceURL: URL
        let remoteURL: String?
        let needsDuration: Bool
    }

    private struct UniqueAudioJob: Sendable {
        let key: String
        let sourceURL: URL
        let preferredExtension: String
        let needsDuration: Bool
    }

    private struct UniqueAudioOutcome: Sendable {
        let key: String
        let relativePath: String
        let duration: Double?
    }

    static let defaultMaxConcurrency = 4

    let store: AttachmentStore
    private(set) var ingested: [String] = []

    static func prepareSlots(
        rawTurns: [JSONInput],
        turns: [SpeakingTurnReviewUpdate]
    ) throws -> [PreparedSlot] {
        var slots: [PreparedSlot] = []
        let count = min(rawTurns.count, turns.count)
        for i in 0..<count {
            let rt = rawTurns[i]
            let turn = turns[i]
            try appendPreparedSlot(
                raw: rt, turnIndex: i, slot: .questionAudio,
                remoteURL: turn.questionAudioUrl, needsDuration: turn.questionAudioDurationSec == nil,
                into: &slots
            )
            try appendPreparedSlot(
                raw: rt, turnIndex: i, slot: .userAudio,
                remoteURL: turn.userAudioUrl, needsDuration: turn.userAudioDurationSec == nil,
                into: &slots
            )
            try appendPreparedSlot(
                raw: rt, turnIndex: i, slot: .modelAnswerAudio,
                remoteURL: nil, needsDuration: turn.modelAnswerAudioDurationSec == nil,
                into: &slots
            )
        }
        return slots
    }

    static func prepareSlots(
        rawQuestions: [JSONInput],
        questions: [CapturedSpeakingQuestionDraft]
    ) throws -> [PreparedSlot] {
        var slots: [PreparedSlot] = []
        for i in rawQuestions.indices {
            let rq = rawQuestions[i]
            if i < questions.count {
                let q = questions[i]
                try appendPreparedSlot(
                    raw: rq, turnIndex: i, slot: .questionAudio,
                    remoteURL: q.questionAudioUrl, needsDuration: q.questionAudioDurationSec == nil,
                    into: &slots
                )
                try appendPreparedSlot(
                    raw: rq, turnIndex: i, slot: .userAudio,
                    remoteURL: q.userAudioUrl, needsDuration: q.userAudioDurationSec == nil,
                    into: &slots
                )
            } else {
                for slot in [SlotKind.questionAudio, .userAudio] {
                    if let t = rq.str("\(slot.prefix)_source_file").map(trim), !t.isEmpty {
                        try resolveExistingFileURL(t, notFoundPrefix: "Audio source file", requireReadableNonEmpty: true)
                    }
                }
            }
        }
        return slots
    }

    private static func appendPreparedSlot(
        raw: JSONInput,
        turnIndex: Int,
        slot: SlotKind,
        remoteURL: String?,
        needsDuration: Bool,
        into slots: inout [PreparedSlot]
    ) throws {
        guard let src = raw.str("\(slot.prefix)_source_file").map(trim), !src.isEmpty else { return }
        let url = try resolveExistingFileURL(src, notFoundPrefix: "Audio source file", requireReadableNonEmpty: true)
        let normalizedRemote = remoteURL.map(trim).flatMap { $0.isEmpty ? nil : $0 }
        slots.append(PreparedSlot(
            turnIndex: turnIndex,
            slot: slot,
            sourceKey: url.path(percentEncoded: false),
            sourceURL: url,
            remoteURL: normalizedRemote,
            needsDuration: needsDuration
        ))
    }

    private static func runBatchWorkers(
        jobs: [UniqueAudioJob],
        store: AttachmentStore,
        maxConcurrency: Int
    ) async throws -> [String: UniqueAudioOutcome] {
        guard !jobs.isEmpty else { return [:] }
        let limit = max(1, min(maxConcurrency, jobs.count))
        var outcomes: [String: UniqueAudioOutcome] = [:]
        outcomes.reserveCapacity(jobs.count)
        try await withThrowingTaskGroup(of: UniqueAudioOutcome.self) { group in
            var nextIdx = 0
            func enqueueNext() {
                let job = jobs[nextIdx]
                nextIdx += 1
                group.addTask {
                    let rel = try store.saveAttachment(
                        fromFileURL: job.sourceURL,
                        kind: .audio,
                        preferredExtension: job.preferredExtension
                    )
                    let duration: Double?
                    if job.needsDuration {
                        duration = await probeLocalAudioDurationSeconds(
                            at: store.existingFileURL(forRelativePath: rel) ?? job.sourceURL
                        )
                    } else {
                        duration = nil
                    }
                    return UniqueAudioOutcome(key: job.key, relativePath: rel, duration: duration)
                }
            }
            while nextIdx < limit {
                enqueueNext()
            }
            while let outcome = try await group.next() {
                outcomes[outcome.key] = outcome
                if nextIdx < jobs.count {
                    enqueueNext()
                }
            }
        }
        return outcomes
    }

    private mutating func executeBatch(
        _ slots: [PreparedSlot],
        maxConcurrency: Int = defaultMaxConcurrency
    ) throws -> [String: UniqueAudioOutcome] {
        guard !slots.isEmpty else { return [:] }
        var jobIndexByKey: [String: Int] = [:]
        var uniqueJobs: [UniqueAudioJob] = []
        uniqueJobs.reserveCapacity(slots.count)
        for slot in slots {
            if let existingIdx = jobIndexByKey[slot.sourceKey] {
                if slot.needsDuration && !uniqueJobs[existingIdx].needsDuration {
                    let prev = uniqueJobs[existingIdx]
                    uniqueJobs[existingIdx] = UniqueAudioJob(
                        key: prev.key,
                        sourceURL: prev.sourceURL,
                        preferredExtension: prev.preferredExtension,
                        needsDuration: true
                    )
                }
            } else {
                let ext = trim(slot.sourceURL.pathExtension)
                jobIndexByKey[slot.sourceKey] = uniqueJobs.count
                uniqueJobs.append(UniqueAudioJob(
                    key: slot.sourceKey,
                    sourceURL: slot.sourceURL,
                    preferredExtension: ext.isEmpty ? "mp3" : ext,
                    needsDuration: slot.needsDuration
                ))
            }
        }

        let storeCopy = store
        let jobsCopy = uniqueJobs
        let outcomesByKey = try runAsyncThrowingSync {
            try await Self.runBatchWorkers(jobs: jobsCopy, store: storeCopy, maxConcurrency: maxConcurrency)
        }

        var remoteEntries: [(remoteURL: String, relativePath: String)] = []
        remoteEntries.reserveCapacity(slots.count)
        for slot in slots {
            guard let outcome = outcomesByKey[slot.sourceKey] else { continue }
            ingested.append(outcome.relativePath)
            if let remote = slot.remoteURL {
                remoteEntries.append((remoteURL: remote, relativePath: outcome.relativePath))
            }
        }
        if !remoteEntries.isEmpty {
            try store.recordCachedMediaBatch(remoteEntries)
        }
        return outcomesByKey
    }

    mutating func ingestBatch(
        _ slots: [PreparedSlot],
        into turns: inout [SpeakingTurnReviewUpdate],
        maxConcurrency: Int = defaultMaxConcurrency
    ) throws {
        let outcomesByKey = try executeBatch(slots, maxConcurrency: maxConcurrency)
        for slot in slots {
            guard slot.turnIndex < turns.count, let outcome = outcomesByKey[slot.sourceKey] else { continue }
            switch slot.slot {
            case .questionAudio:
                turns[slot.turnIndex].questionAudioLocalPath = outcome.relativePath
                if turns[slot.turnIndex].questionAudioDurationSec == nil {
                    turns[slot.turnIndex].questionAudioDurationSec = outcome.duration
                }
            case .userAudio:
                turns[slot.turnIndex].userAudioLocalPath = outcome.relativePath
                if turns[slot.turnIndex].userAudioDurationSec == nil {
                    turns[slot.turnIndex].userAudioDurationSec = outcome.duration
                }
            case .modelAnswerAudio:
                turns[slot.turnIndex].modelAnswerAudioLocalPath = outcome.relativePath
                if turns[slot.turnIndex].modelAnswerAudioDurationSec == nil {
                    turns[slot.turnIndex].modelAnswerAudioDurationSec = outcome.duration
                }
            }
        }
    }

    mutating func ingestBatch(
        _ slots: [PreparedSlot],
        into questions: inout [CapturedSpeakingQuestionDraft],
        maxConcurrency: Int = defaultMaxConcurrency
    ) throws {
        let outcomesByKey = try executeBatch(slots, maxConcurrency: maxConcurrency)
        for slot in slots {
            guard slot.turnIndex < questions.count, let outcome = outcomesByKey[slot.sourceKey] else { continue }
            switch slot.slot {
            case .questionAudio:
                questions[slot.turnIndex].questionAudioLocalPath = outcome.relativePath
                if questions[slot.turnIndex].questionAudioDurationSec == nil {
                    questions[slot.turnIndex].questionAudioDurationSec = outcome.duration
                }
            case .userAudio:
                questions[slot.turnIndex].userAudioLocalPath = outcome.relativePath
                if questions[slot.turnIndex].userAudioDurationSec == nil {
                    questions[slot.turnIndex].userAudioDurationSec = outcome.duration
                }
            case .modelAnswerAudio:
                break
            }
        }
    }
}

private func writeClipListResultJSON(_ result: ClipListResult) throws {
    var buf: [UInt8] = []
    buf.reserveCapacity(max(512, result.clips.count * 520 + result.skillSourceGroups.count * 256))
    let hex: [UInt8] = Array("0123456789abcdef".utf8)

    @inline(__always) func raw(_ s: StaticString) { s.withUTF8Buffer { buf.append(contentsOf: $0) } }
    @inline(__always) func fNum<T: FixedWidthInteger>(_ k: StaticString, _ v: T) {
        raw(k)
        var t = String(v)
        t.withUTF8 { buf.append(contentsOf: $0) }
    }
    func str(_ s: String) {
        buf.append(0x22)
        var copy = s
        copy.withUTF8 { bytes in
            var segStart = 0
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0x22 || b == 0x5C || b == 0x2F || b < 0x20 {
                    if i > segStart { buf.append(contentsOf: bytes[segStart..<i]) }
                    buf.append(0x5C)
                    switch b {
                    case 0x22, 0x5C, 0x2F: buf.append(b)
                    case 0x08: buf.append(0x62)
                    case 0x0C: buf.append(0x66)
                    case 0x0A: buf.append(0x6E)
                    case 0x0D: buf.append(0x72)
                    case 0x09: buf.append(0x74)
                    default: buf.append(contentsOf: [0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0x0F)]])
                    }
                    segStart = i + 1
                }
            }
            if segStart < bytes.count { buf.append(contentsOf: bytes[segStart..<bytes.count]) }
        }
        buf.append(0x22)
    }
    @inline(__always) func fStr(_ k: StaticString, _ v: String) {
        raw(k)
        str(v)
    }
    @inline(__always) func fOpt(_ k: StaticString, _ v: String?) {
        raw(k)
        if let v { str(v) } else { raw("null") }
    }
    @inline(__always) func fBool(_ k: StaticString, _ v: Bool) {
        raw(k)
        raw(v ? "true" : "false")
    }
    @inline(__always) func emitArray<T>(_ open: StaticString, _ items: [T], _ emit: (T) -> Void) {
        raw(open)
        for (idx, item) in items.enumerated() {
            if idx > 0 { buf.append(0x2C) }
            emit(item)
            buf.append(0x7D)
        }
    }

    emitArray("{\"clips\":[", result.clips) { c in
        fStr("{\"context_sentence\":", c.contextSentence)
        fStr(",\"created_at\":", c.createdAt)
        fNum(",\"highlight_end\":", c.highlightEnd)
        fNum(",\"highlight_start\":", c.highlightStart)
        fNum(",\"id\":", c.id)
        fBool(",\"is_mastered\":", c.isMastered)
        fOpt(",\"last_recalled_at\":", c.lastRecalledAt)
        fOpt(",\"mastered_at\":", c.masteredAt)
        fStr(",\"meaning\":", c.meaning)
        fStr(",\"note\":", c.note)
        fNum(",\"priority\":", c.priority.rawValue)
        fNum(",\"recall_streak\":", c.recallStreak)
        fStr(",\"selected_text\":", c.selectedText)
        fStr(",\"skill\":", c.skill.rawValue)
        fStr(",\"source_test\":", c.sourceTest)
        fStr(",\"source_url\":", c.sourceURL)
        fStr(",\"updated_at\":", c.updatedAt)
    }
    emitArray("],\"skill_source_groups\":[", result.skillSourceGroups) { g in
        fStr("{\"skill\":", g.skill.rawValue)
        emitArray(",\"sources\":[", g.sources) { src in
            fNum("{\"count\":", src.count)
            fStr(",\"display_name\":", src.displayName)
            fBool(",\"is_unclassified\":", src.isUnclassified)
            fStr(",\"latest_created_at\":", src.latestCreatedAt)
            fStr(",\"skill\":", src.skill.rawValue)
            fStr(",\"source_test\":", src.sourceTest)
        }
        fNum("],\"total_count\":", g.totalCount)
    }
    fNum("],\"total_count\":", result.totalCount)
    raw("}\n")
    try FileHandle.standardOutput.write(contentsOf: buf)
}

private final class ConcurrentStressAccumulator: Sendable {
    private struct State: Sendable {
        var readOps = 0, writeOps = 0, busyErrors = 0, otherErrors = 0
    }
    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    var readOps: Int { state.withLock { $0.readOps } }
    var writeOps: Int { state.withLock { $0.writeOps } }
    var busyErrors: Int { state.withLock { $0.busyErrors } }
    var otherErrors: Int { state.withLock { $0.otherErrors } }
    func recordRead() { state.withLock { $0.readOps += 1 } }
    func recordWrite() { state.withLock { $0.writeOps += 1 } }
    func recordError(_ err: Error) {
        let l = err.localizedDescription.lowercased()
        state.withLock { if l.contains("busy") || l.contains("locked") { $0.busyErrors += 1 } else { $0.otherErrors += 1 } }
    }
}

private func withSQLite(_ path: String, _ body: (OpaquePointer) throws -> Void) throws {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
        if let handle { sqlite3_close_v2(handle) }
        throw CLIError.invalidArgument("Failed to open SQLite DB at \(path)")
    }
    defer { sqlite3_close_v2(db) }
    try body(db)
}

private func execSQLite(_ db: OpaquePointer, _ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
        let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
        if let err { sqlite3_free(err) }
        throw CLIError.invalidArgument("SQLite exec failed: \(msg)")
    }
}

private func benchFinite(_ v: Double) -> Double { v.isFinite ? (v * 1000.0).rounded() / 1000.0 : 0.0 }

private func benchMeanMicros(_ iterations: Int, setup: () -> Void = {}, _ body: () throws -> Void) rethrows -> Double {
    let runs = max(1, iterations)
    let clock = ContinuousClock()
    var total: Duration = .zero
    for _ in 0..<runs {
        setup()
        let elapsed = try clock.measure(body)
        if elapsed > .zero { total += elapsed }
    }
    return total.elapsedMicrosecondsDouble / Double(runs)
}

private func benchMetric(
    cold: Double, hot: Double? = nil, ops: Double? = nil, extra: [String: JSONVal] = [:]
) -> JSONVal {
    let resolvedHot = hot ?? cold
    let sh = max(resolvedHot, 0.001)
    var obj = extra
    obj["cold_us"] = j(benchFinite(cold))
    obj["hot_us"] = j(benchFinite(resolvedHot))
    obj["speedup_x"] = j(hot == nil ? 1.0 : benchFinite(max(cold, 0.001) / sh))
    obj["ops_per_sec"] = j(benchFinite(ops ?? (1_000_000.0 / sh)))
    return .object(obj)
}

private func benchSeedSyntheticSQLiteDatabase(at dbPath: String, clipCount: Int, logCount: Int, attemptsPerLog: Int) throws {
    _ = try DatabaseManager(path: dbPath)
    try withSQLite(dbPath) { db in
        func insertBatched(_ header: String, _ rows: [String], chunk: Int = 500) throws {
            for i in stride(from: 0, to: rows.count, by: chunk) {
                try execSQLite(db, "\(header) VALUES \(rows[i..<min(i + chunk, rows.count)].joined(separator: ","));")
            }
        }
        try execSQLite(db, "PRAGMA busy_timeout = 5000; PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; BEGIN IMMEDIATE;")
        do {
            let skills = ["listening", "reading", "writing", "speaking"]
            let errCodes = ["spelling_form", "distractor_trap", "missed_blank", "needs_review", "tfng_logic", "synonym_miss"]
            let logCols = "practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint"
            try insertBatched("INSERT INTO practice_logs (\(logCols))", (1...logCount).map { i in
                let isL = (i % 2 == 0), totalQ = (i % 3 == 0) ? 40 : (isL ? 10 : 13)
                let rawScore = max(1, min(totalQ, (totalQ * (60 + (i % 30))) / 100))
                let bandSQL = (i % 3 == 0) ? String(format: "%.1f", 5.5 + Double(i % 5) * 0.5) : "NULL"
                let day = String(format: "2026-%02d-%02d", 1 + (i % 11), 1 + (i % 27))
                let base = "剑\(14 + i % 6) Test \(1 + (i / 4) % 4)"
                let name = (i % 3 == 0) ? base : "\(base) \(isL ? "Part" : "Passage") \(1 + i % (isL ? 4 : 3))"
                return "('\(day)','\(isL ? "listening" : "reading")','\(name)',\(rawScore),\(bandSQL),'bench-fp-\(i)')"
            })
            let qCols = "log_id, q_num, part, question_type, user_answer, correct_answer, is_correct, is_guessed, auto_error_type"
            try insertBatched("INSERT INTO question_items (\(qCols))", (1...logCount).flatMap { logIdx in
                let maxPart = (logIdx % 2 == 0) ? 4 : 3
                return (1...attemptsPerLog).map { q in
                    let ok = ((logIdx + q) % 4 != 0) ? 1 : 0, guess = (ok == 1 && q % 11 == 0) ? 1 : 0
                    let err = ok == 0 ? errCodes[(logIdx + q) % errCodes.count] : (guess == 1 ? "guessed_lucky" : "")
                    return "(\(logIdx),\(q),\(1 + (q - 1) % maxPart),'gap_fill','ans\(q)','ans\(q)',\(ok),\(guess),'\(err)')"
                }
            })
            let cCols = "selected_text, context_sentence, highlight_start, highlight_end, note, meaning, skill, source_test, "
                + "is_mastered, recall_streak"
            try insertBatched("INSERT INTO study_clips (\(cCols))", (1...clipCount).map { c in
                let src = "剑\(15 + c % 5) Test \(1 + c % 4) Passage \(1 + c % 3)"
                let ctx = "Academic researchers consistently examine term_\(c) across longitudinal field studies."
                return "('term_\(c)','\(ctx)',40,\(45 + String(c).count),'note \(c)','meaning \(c)','\(skills[c % 4])','\(src)',"
                    + "\(c % 5 == 0 ? 1 : 0),\(c % 3))"
            }, chunk: 250)
            try execSQLite(db, """
                INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status,
                    band_overall, tr_score, cc_score, lr_score, gra_score) VALUES
                    ('2026-12-01', 'task1', '剑18 Test 1 Task 1', 'The chart illustrates energy usage.',
                     'Overall, renewable energy rose sharply.', 182, 'graded', 6.5, 7, 7, 6, 6),
                    ('2026-12-02', 'task2', '剑18 Test 1 Task 2', 'Some believe remote work improves productivity.',
                     'Although remote work offers flexibility, collaboration remains vital.', 278, 'graded', 7.0, 7, 7, 7, 7);
                INSERT INTO speaking_sessions (practiced_date, topic_title, band_overall, fc_score, lr_score, gra_score, p_score)
                    VALUES ('2026-12-01', 'Urban Transport', 6.5, 7, 7, 6, 6);
                COMMIT;
                """)
        } catch {
            try? execSQLite(db, "ROLLBACK;")
            throw error
        }
    }
}

private func runBenchmarkSubcommand(args: [String]) throws -> JSONVal {
    let flags = try CLIFlags.parse(args: args, subcommand: "bench", valueFlags: ["db", "iterations"])
    let iterations = try flags.int("iterations", min: 1) ?? 50, fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(component: "ielts-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let envPath = expandOptionalPath(ProcessInfo.processInfo.environment["IELTS_DB_PATH"]).flatMap { fm.fileExists(atPath: $0) ? $0 : nil }
    let syntheticPath = tempDir.appending(component: "synthetic_stress.db", directoryHint: .notDirectory).path(percentEncoded: false)
    let targetDbPath = expandOptionalPath(flags.str("db")) ?? envPath ?? syntheticPath
    if targetDbPath == syntheticPath {
        try benchSeedSyntheticSQLiteDatabase(at: targetDbPath, clipCount: 500, logCount: 60, attemptsPerLog: 34)
    }

    let db = try DatabaseManager(path: targetDbPath), coldRuns = max(3, min(iterations, 10))
    func measureColdHot(reset: () -> Void, _ op: () throws -> Void) rethrows -> JSONVal {
        let cold = try benchMeanMicros(coldRuns, setup: reset, op)
        try op()
        return benchMetric(cold: cold, hot: try benchMeanMicros(iterations, op))
    }

    let dashMetric = try measureColdHot(reset: { db.invalidateReadCache() }) { _ = try db.fetchDashboardSnapshot() }
    let clipsMetric = try measureColdHot(reset: { db.invalidateReadCache() }) { _ = try db.fetchStudyClips(mastered: .all, filter: .all) }
    let objMetric = try measureColdHot(reset: {
        db.invalidateReadCache()
        ObjectiveSetAssembler.clearParseCache()
    }) { _ = try db.fetchObjectiveSet() }

    let sampleFixes: [WritingInlineFix] = [
        .init(originalSlice: "peoples", replacement: "citizens", category: .grammar),
        .init(originalSlice: "governement", replacement: "government", category: .spelling),
        .init(originalSlice: "public transports", replacement: "public transit", category: .lexical),
        .init(originalSlice: "congestions", replacement: "congestion", category: .grammar),
    ]
    let sampleSentences: [(String, String)] = (1...12).map { i in (
        "In modern societies (\(i)), many peoples believe that governement funding for public transports "
            + "should increase rapidly because urban congestions causes serious environmental damages every year.",
        "In contemporary societies (\(i)), many citizens argue that government investment in public transit "
            + "should expand substantially because urban congestion causes severe environmental degradation each year."
    ) }
    let diffMetric = measureColdHot(reset: { WritingInlineDiffEngine.clearCache() }) {
        for (o, r) in sampleSentences {
            _ = WritingInlineDiffEngine.attributedSentence(original: o, fixes: sampleFixes)
            _ = WritingInlineDiffEngine.attributedSentence(original: o, revised: r)
        }
    }

    let batchSize = 1000
    let templates: [(Int, String, String, Bool, Bool, String)] = [
        (1, "library", "library", true, false, ""), (2, "B", "B", true, true, ""),
        (3, "", "museum", false, false, ""), (3, "", "museum", false, false, ""),
        (1, "acommodation", "accommodation", false, false, ""), (1, "14", "40", false, false, ""),
        (2, "Tuesday", "Thursday", false, false,
         "Initially the workshop was booked for Tuesday, but we had to move it to Thursday afternoon."),
        (4, "plastic", "ceramic", false, false, "Early vessels were primarily fired from local clay into durable ceramic containers."),
    ]
    let batch: [ListeningClassificationInput] = (1...batchSize).map { i in
        let t = templates[i % 8]
        return .init(qNum: i, part: t.0, userAnswer: t.1, correctAnswer: t.2, isCorrect: t.3, isGuessed: t.4, officialExplanation: t.5)
    }
    let classifyUs = benchMeanMicros(coldRuns) { _ = ErrorClassifier.classifyListening(batch) }
    let classifyOps = Double(batchSize) / max(classifyUs / 1_000_000.0, 1e-9)

    let stressDbPath = tempDir.appending(component: "rw_stress.db", directoryHint: .notDirectory).path(percentEncoded: false)
    try benchSeedSyntheticSQLiteDatabase(at: stressDbPath, clipCount: 120, logCount: 12, attemptsPerLog: 20)
    let stressDB = try DatabaseManager(path: stressDbPath), readerCount = 4
    let stats = ConcurrentStressAccumulator(), group = DispatchGroup()
    let queue = DispatchQueue(label: "com.ieltsworkbench.bench.stress", qos: .userInitiated, attributes: .concurrent)

    func spawn(_ count: Int, _ body: @escaping (Int) throws -> Void) {
        group.enter()
        queue.async {
            defer { group.leave() }
            for op in 0..<count { do { try body(op) } catch { stats.recordError(error) } }
        }
    }

    let stressClock = ContinuousClock()
    let stressStart = stressClock.now
    for rIdx in 0..<readerCount {
        spawn(max(25, iterations)) { op in
            switch (rIdx + op) % 4 {
            case 0: _ = try stressDB.fetchDashboardSnapshot()
            case 1: _ = try stressDB.fetchStudyClips(mastered: .all, filter: .all)
            case 2: _ = try stressDB.fetchPracticeLogs(skill: nil)
            default: _ = try stressDB.fetchObjectiveSet()
            }
            stats.recordRead()
        }
    }
    spawn(max(20, iterations)) { op in
        switch op % 3 {
        case 0: try stressDB.updateSetting(key: "bench_probe_key", value: "v\(op)")
        case 1:
            let up = try stressDB.upsertStudyClip(
                selectedText: "stress_word_\(op)", contextSentence: "Concurrent WAL stress verifies stress_word_\(op) safely.",
                note: "iter \(op)", skill: .reading, sourceTest: "Stress Suite"
            )
            _ = try stressDB.updateStudyClipNote(id: up.id, note: "updated \(op)")
        default:
            let up = try stressDB.upsertStudyClip(
                selectedText: "transient_\(op)", contextSentence: "Transient clip transient_\(op) is deleted after toggle.",
                skill: .listening, sourceTest: "Stress Suite"
            )
            _ = try stressDB.toggleStudyClipMastered(id: up.id, isMastered: true)
            _ = try stressDB.deleteStudyClip(id: up.id)
        }
        stats.recordWrite()
    }
    group.wait()
    let stressUs = stressStart.duration(to: stressClock.now).elapsedMicrosecondsDouble
    let stressOps = Double(stats.readOps + stats.writeOps) / max(stressUs / 1_000_000.0, 1e-9)

    let externalOK = (try? { () throws -> Bool in
        _ = try stressDB.fetchSettings()
        let before = try stressDB.fetchStudyClips(mastered: .all, filter: .all)
        try withSQLite(stressDbPath) { extDB in
            try execSQLite(extDB, """
                PRAGMA busy_timeout = 5000;
                INSERT INTO settings (key, value)
                VALUES ('__external_probe__', 'ext_commit_v2')
                ON CONFLICT(key) DO UPDATE SET value = 'ext_commit_v2';
                INSERT INTO study_clips (selected_text, context_sentence, skill, source_test)
                VALUES ('ubiquitous_ext_probe', 'External process wrote ubiquitous_ext_probe directly to SQLite.',
                        'reading', 'External Probe');
                """)
        }
        let cAfter = try stressDB.fetchStudyClips(mastered: .all, filter: .all)
        return (try stressDB.fetchSettings())["__external_probe__"] == "ext_commit_v2"
            && cAfter.totalCount == before.totalCount + 1
            && cAfter.clips.contains { $0.selectedText == "ubiquitous_ext_probe" }
    }()) ?? false

    return [
        "db_path": j(targetDbPath), "iterations": j(iterations), "external_cache_invalidation_verified": j(externalOK),
        "benchmarks": [
            "dashboard_snapshot": dashMetric, "study_clips_query": clipsMetric,
            "objective_set_assemble": objMetric, "writing_inline_diff": diffMetric,
            "error_classifier_batch": benchMetric(cold: classifyUs, ops: classifyOps, extra: ["batch_size": j(batchSize)]),
            "concurrent_rw_stress": benchMetric(cold: stressUs, ops: stressOps, extra: [
                "readers": j(readerCount), "writers": j(1), "total_read_ops": j(stats.readOps),
                "total_write_ops": j(stats.writeOps), "busy_errors": j(stats.busyErrors),
                "other_errors": j(stats.otherErrors), "errors": j(stats.busyErrors + stats.otherErrors),
            ]),
        ],
    ]
}

private func targetTableName(for targetType: String) -> String {
    switch targetType {
    case "practice_log": "practice_logs"
    case "writing_submission": "writing_submissions"
    case "speaking_session": "speaking_sessions"
    default: targetType
    }
}

private func decodeReviewDrillDrafts(from rawValue: Any?, fieldName: String) throws -> [ReviewDrillDraft] {
    guard let list = rawValue as? [Any] else { throw CLIError.invalidArgument("Field '\(fieldName)' must be a JSON array.") }
    func validateEnumField<E: RawRepresentable>(
        _ dict: [String: Any], idx: Int, key: String, expected: String, type: E.Type
    ) throws where E.RawValue == String {
        guard let raw = dict[key], !(raw is NSNull) else { return }
        guard let s = raw as? String else { throw CLIError.invalidArgument("\(fieldName)[\(idx)].\(key) must be a string.") }
        let norm = trim(s).lowercased()
        if !norm.isEmpty && E(rawValue: norm) == nil {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)].\(key) '\(s)' is invalid (expected \(expected)).")
        }
    }
    for (idx, elem) in list.enumerated() {
        guard let dict = elem as? [String: Any] else {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)] must be a JSON object.")
        }
        try validateEnumField(dict, idx: idx, key: "skill", expected: "listening|reading|writing|speaking", type: ReviewDrillSkill.self)
        try validateEnumField(dict, idx: idx, key: "drill_kind", expected: "cloze|spoken_retell", type: ReviewDrillKind.self)
    }
    return try cliJSONDecoder.decode([ReviewDrillDraft].self, from: try JSONSerialization.data(withJSONObject: list))
}

private func parseOptionalJSONInt64(_ inp: JSONInput, key: String) throws -> Int64? {
    guard let raw = inp.raw[key], !(raw is NSNull) else { return nil }
    if let v = inp.int64(key) { return v }
    if let s = raw as? String, !trim(s).isEmpty, let v = Int64(trim(s)) { return v }
    throw CLIError.invalidArgument("Invalid integer value for '\(key)'.")
}

private func parseFlagDrillTarget(_ flags: CLIFlags, errorMessage: String) throws -> ReviewDrillTarget? {
    let list: [ReviewDrillTarget] = [
        try flags.int64("log-id").map(ReviewDrillTarget.practiceLog),
        try flags.int64("writing-id").map(ReviewDrillTarget.writingSubmission),
        try flags.int64("speaking-id").map(ReviewDrillTarget.speakingSession),
    ].compactMap { $0 }
    guard list.count <= 1 else { throw CLIError.invalidArgument(errorMessage) }
    return list.first
}

private func parseReviewDrillTargetFromObject(_ inp: JSONInput) throws -> ReviewDrillTarget? {
    var candidates: [ReviewDrillTarget] = [
        try parseOptionalJSONInt64(inp, key: "log_id").map(ReviewDrillTarget.practiceLog),
        try parseOptionalJSONInt64(inp, key: "writing_submission_id").map(ReviewDrillTarget.writingSubmission),
        try parseOptionalJSONInt64(inp, key: "speaking_session_id").map(ReviewDrillTarget.speakingSession),
    ].compactMap { $0 }
    let hasType = inp.raw["target_type"].map { !($0 is NSNull) } ?? false
    let hasId = inp.raw["record_id"].map { !($0 is NSNull) } ?? false
    if hasType || hasId {
        guard let rawType = inp.str("target_type").map(trim), !rawType.isEmpty else {
            throw CLIError.invalidArgument("Field 'target_type' must be a non-empty string when 'record_id' is provided.")
        }
        guard let rid = try parseOptionalJSONInt64(inp, key: "record_id") else {
            throw CLIError.invalidArgument("Field 'record_id' is required when 'target_type' is provided.")
        }
        switch rawType.lowercased() {
        case "practice_log": candidates.append(.practiceLog(rid))
        case "writing_submission": candidates.append(.writingSubmission(rid))
        case "speaking_session": candidates.append(.speakingSession(rid))
        default: throw CLIError.invalidArgument("Invalid target_type '\(rawType)' (expected practice_log|writing_submission|speaking_session).")
        }
    }
    guard candidates.count <= 1 else {
        throw CLIError.invalidArgument("Ambiguous drill target: specify only one of log_id, writing_submission_id, speaking_session_id, or target_type+record_id.")
    }
    return candidates.first
}

private func parseReviewDrillSyncTarget(input: JSONInput, flags: CLIFlags) throws -> ReviewDrillTarget {
    let flagTarget = try parseFlagDrillTarget(flags, errorMessage: "Specify at most one of --log-id, --writing-id, or --speaking-id.")
    let jsonTarget = try parseReviewDrillTargetFromObject(input)
    if let cli = flagTarget, let body = jsonTarget {
        guard cli == body else {
            throw CLIError.invalidArgument("Conflicting targets between CLI flag (\(cli.targetType)#\(cli.recordId)) and JSON input (\(body.targetType)#\(body.recordId)).")
        }
        return cli
    }
    if let resolved = flagTarget ?? jsonTarget { return resolved }
    throw CLIError.invalidArgument("review-drills-sync requires a target (log_id, writing_submission_id, speaking_session_id, or target_type + record_id).")
}

private func persistCLIObsEvent(
    db: DatabaseManager, type: ObsUIEventType, entityType: String, entityId: String?,
    durationMs: Int, meta: [String: JSONVal], warningLabel: String
) {
    guard !db.isReadOnly else { return }
    let metaJSON: String?
    do {
        let encoded = try cliJSONEncoder.encode(JSONVal.object(meta))
        metaJSON = String(data: encoded, encoding: .utf8)
    } catch {
        let safeErr = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
        ObsLog.cli.warning("Failed to encode \(warningLabel, privacy: .public) telemetry metadata: \(safeErr, privacy: .public)")
        metaJSON = nil
    }
    let event = ObsUIEventDraft(
        sessionId: "cli-\(UUID().uuidString.lowercased())", ts: ObsTimestamp.nowISO8601(),
        rawEventType: type.rawValue, entityType: entityType, entityId: entityId,
        durationMs: max(0, durationMs), metaJSON: metaJSON
    )
    do { _ = try db.insertObservabilityBatch(ObsBatch(uiEvents: [event])) }
    catch {
        let safeErr = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
        ObsLog.cli.warning("Failed to persist \(warningLabel, privacy: .public) telemetry event: \(safeErr, privacy: .public)")
    }
}

private func classifyCLIError(_ error: Error) -> (category: ObsErrorCategory, errorType: String) {
    if let cliErr = error as? CLIError {
        switch cliErr {
        case .missingSubcommand: return (.validation, "missing_subcommand")
        case .unknownSubcommand: return (.validation, "unknown_subcommand")
        case .emptyInput: return (.validation, "empty_input")
        case .invalidArgument: return (.validation, "invalid_argument")
        case .strictAlignmentFailed: return (.validation, "strict_alignment_failed")
        }
    }
    if error is DatabaseError { return (.database, String(describing: type(of: error))) }
    if error is AttachmentStoreError { return (.storage, String(describing: type(of: error))) }
    if error is BandCalculationError || error is DecodingError { return (.validation, String(describing: type(of: error))) }
    return (.unknown, String(describing: type(of: error)))
}

private func logCLIFailure(
    subcommand: String,
    category: ObsErrorCategory,
    errorType: String,
    errorMessage: String,
    durationMs: Int,
    targetType: String? = nil,
    recordId: Int64? = nil,
    alignmentErrorCount: Int? = nil
) {
    let safeSubcommand = ObsSanitizer.sanitizeText(subcommand, maxLength: 128)
    let safeErrorType = ObsSanitizer.sanitizeText(errorType, maxLength: 128)
    let safeSummary = ObsSanitizer.sanitizeText(errorMessage, maxLength: 512)
    let clampedDurationMs = max(0, durationMs)
    if let targetType, !targetType.isEmpty {
        let safeTargetType = ObsSanitizer.sanitizeText(targetType, maxLength: 128)
        let recordLabel = recordId.map(String.init) ?? "none"
        let alignmentCount = max(0, alignmentErrorCount ?? 0)
        ObsLog.cli.error(
            "CLI command=\(safeSubcommand, privacy: .public) failed category=\(category.rawValue, privacy: .public) error_type=\(safeErrorType, privacy: .public) target=\(safeTargetType, privacy: .public)#\(recordLabel, privacy: .public) alignment_errors=\(alignmentCount) duration_ms=\(clampedDurationMs) detail=\(safeSummary, privacy: .public)"
        )
    } else {
        ObsLog.cli.error(
            "CLI command=\(safeSubcommand, privacy: .public) failed category=\(category.rawValue, privacy: .public) error_type=\(safeErrorType, privacy: .public) duration_ms=\(clampedDurationMs) detail=\(safeSummary, privacy: .public)"
        )
    }
}

private func recordDrillSyncTelemetry(
    db: DatabaseManager, result: ReviewDrillSyncResult, strict: Bool, sourceCommand: String, durationMs: Int
) {
    let targetTable = targetTableName(for: result.targetType)
    ObsLog.drills.info(
        "CLI \(sourceCommand, privacy: .public) synced skill=\(result.skill.rawValue, privacy: .public) target=\(targetTable, privacy: .public)#\(result.recordId) total=\(result.totalCount) inserted=\(result.insertedCount) updated=\(result.updatedCount) preserved_passed=\(result.preservedPassedCount) deleted=\(result.deletedCount) strict=\(strict) reset_progress=\(result.resetProgress)"
    )
    persistCLIObsEvent(
        db: db, type: .drillSync, entityType: targetTable, entityId: String(result.recordId), durationMs: durationMs,
        meta: [
            "skill": j(result.skill.rawValue), "target_table": j(targetTable), "target_id": j(result.recordId),
            "total": j(result.totalCount), "inserted": j(result.insertedCount), "updated": j(result.updatedCount),
            "preserved_passed": j(result.preservedPassedCount), "deleted": j(result.deletedCount),
            "strict": j(strict), "reset_progress": j(result.resetProgress), "source": j(sourceCommand),
        ],
        warningLabel: "drill_sync"
    )
}

private func executeStrictDrillOp<T>(
    db: DatabaseManager, target: ReviewDrillTarget, drills: [ReviewDrillDraft], strict: Bool,
    sourceCommand: String, extractSync: (T) -> ReviewDrillSyncResult?, _ body: () throws -> T
) throws -> T {
    let clock = ContinuousClock()
    let startedAt = clock.now
    let value: T
    do {
        value = try body()
    } catch {
        let durationMs = startedAt.duration(to: clock.now).elapsedMillisecondsInt
        var alignmentErrors: [String] = []
        if strict {
            do {
                alignmentErrors = try db.preflightReviewDrills(target: target, drills: drills)
            } catch let preflightError {
                let safePreflightErr = ObsSanitizer.sanitizeText(preflightError.localizedDescription, maxLength: 256)
                ObsLog.cli.warning(
                    "CLI \(sourceCommand, privacy: .public) preflightReviewDrills failed for \(target.targetType, privacy: .public)#\(target.recordId): \(safePreflightErr, privacy: .public)"
                )
            }
            if !alignmentErrors.isEmpty {
                let msg = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                logCLIFailure(
                    subcommand: sourceCommand, category: .validation, errorType: "strict_alignment_failed",
                    errorMessage: msg, durationMs: durationMs,
                    targetType: target.targetType, recordId: target.recordId,
                    alignmentErrorCount: alignmentErrors.count
                )
                cliContext.failureRecorded = true
                throw CLIError.strictAlignmentFailed(message: msg, alignmentErrors: alignmentErrors, targetType: target.targetType, recordId: target.recordId)
            }
        }
        let msg = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        let (category, errorType) = classifyCLIError(error)
        logCLIFailure(
            subcommand: sourceCommand, category: category, errorType: errorType,
            errorMessage: msg, durationMs: durationMs,
            targetType: target.targetType, recordId: target.recordId,
            alignmentErrorCount: alignmentErrors.count
        )
        cliContext.failureRecorded = true
        throw error
    }
    if let syncRes = extractSync(value) {
        let durationMs = startedAt.duration(to: clock.now).elapsedMillisecondsInt
        recordDrillSyncTelemetry(db: db, result: syncRes, strict: strict, sourceCommand: sourceCommand, durationMs: durationMs)
    }
    return value
}

private func handleReviewDrillsSync(args: [String]) throws {
    let flags = try CLIFlags.parse(
        args: args, subcommand: "review-drills-sync",
        valueFlags: ["db", "input-file", "log-id", "writing-id", "speaking-id"], boolFlags: ["strict", "reset-progress"]
    )
    let inp = try JSONInput.parse(try readInputData(file: flags.str("input-file")))
    let target = try parseReviewDrillSyncTarget(input: inp, flags: flags)
    guard inp.raw["review_drills"].map({ !($0 is NSNull) }) ?? false else {
        throw CLIError.invalidArgument("review-drills-sync requires a 'review_drills' JSON array.")
    }
    let drills = try decodeReviewDrillDrafts(from: inp.raw["review_drills"], fieldName: "review_drills")
    let strict = flags.flag("strict"), db = try flags.openDB()
    let result = try executeStrictDrillOp(
        db: db, target: target, drills: drills, strict: strict, sourceCommand: "review-drills-sync", extractSync: { $0 }
    ) {
        try db.syncReviewDrills(target: target, drills: drills, strict: strict, resetProgress: flags.flag("reset-progress"))
    }
    try writeJSON(result)
}

private func handleReviewDrillsInspect(args: [String]) throws {
    let flags = try CLIFlags.parse(
        args: args, subcommand: "review-drills-inspect",
        valueFlags: ["db", "skill", "log-id", "writing-id", "speaking-id"], boolFlags: ["pending", "submitted"]
    )
    let skill: ReviewDrillSkill? = try flags.str("skill").map(trim).flatMap { $0.isEmpty ? nil : $0 }.map {
        try parseEnum($0.lowercased(), ReviewDrillSkill.init(rawValue:), label: "skill")
    }
    let target = try parseFlagDrillTarget(
        flags, errorMessage: "review-drills-inspect accepts at most one of --log-id, --writing-id, or --speaking-id."
    )
    let db = try flags.openDB(readOnly: true)
    let r = try db.inspectReviewDrills(
        skill: skill, target: target, pendingOnly: flags.flag("pending"), submittedOnly: flags.flag("submitted")
    )
    let passed = r.targetType != nil ? (r.totalDrillCount > 0 && r.totalPassedDrillCount == r.totalDrillCount) : r.isRecordPassed
    let awaiting = r.targetType != nil
        ? (r.totalDrillCount > 0 && !passed && (r.totalPassedDrillCount + r.totalSubmittedDrillCount >= r.totalDrillCount))
        : r.isAwaitingAgyReview
    try writeObj([
        "skill_filter": jo(r.skillFilter?.rawValue), "target_type": jo(r.targetType), "record_id": jo(r.recordId),
        "pending_only": j(r.pendingOnly), "submitted_only": j(r.submittedOnly), "scanned_record_count": j(r.scannedRecordCount),
        "total_records_with_drills": j(r.totalRecordsWithDrills), "passed_record_count": j(r.passedRecordCount),
        "pending_record_count": j(r.pendingRecordCount), "missing_drills_record_count": j(r.missingDrillsRecordCount),
        "total_count": j(r.totalDrillCount), "passed_count": j(r.totalPassedDrillCount),
        "submitted_count": j(r.totalSubmittedDrillCount), "pending_count": j(max(0, r.totalDrillCount - r.totalPassedDrillCount)),
        "is_record_passed": j(passed), "is_awaiting_agy_review": j(awaiting), "alignment_error_count": j(r.alignmentErrorCount),
        "alignment_errors": j(r.alignmentErrors), "missing_drills_records": j(r.missingDrillsRecords), "items": j(r.items),
    ])
}

private func decodeReviewDrillGrades(from rawValue: Any?, fieldName: String) throws -> [ReviewDrillGradeInput] {
    guard let list = rawValue as? [Any] else { throw CLIError.invalidArgument("Field '\(fieldName)' must be a JSON array.") }
    guard !list.isEmpty else { throw CLIError.invalidArgument("Field '\(fieldName)' must not be empty.") }
    return try list.enumerated().map { idx, elem in
        guard let dict = elem as? [String: Any] else { throw CLIError.invalidArgument("\(fieldName)[\(idx)] must be a JSON object.") }
        let item = JSONInput(raw: dict)
        guard let drillId = try parseOptionalJSONInt64(item, key: "drill_id") else {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)].drill_id must be an integer.")
        }
        guard let passed = item.bool("passed") else {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)].passed must be a boolean.")
        }
        guard let transcript = item.str("user_transcript").map(trim), !transcript.isEmpty else {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)].user_transcript must be a non-empty string.")
        }
        guard let feedback = item.str("agy_feedback").map(trim), !feedback.isEmpty else {
            throw CLIError.invalidArgument("\(fieldName)[\(idx)].agy_feedback must be a non-empty string.")
        }
        return ReviewDrillGradeInput(drillId: drillId, passed: passed, userTranscript: transcript, agyFeedback: feedback)
    }
}

private func handleReviewDrillsGrade(args: [String]) throws {
    let flags = try CLIFlags.parse(args: args, subcommand: "review-drills-grade", valueFlags: ["db", "input-file"])
    let grades = try decodeReviewDrillGrades(from: try JSONInput.parse(try readInputData(file: flags.str("input-file"))).raw["grades"], fieldName: "grades")
    let db = try flags.openDB()
    let clock = ContinuousClock()
    let startedAt = clock.now
    let result = try db.gradeReviewDrills(grades: grades)
    let durationMs = startedAt.duration(to: clock.now).elapsedMillisecondsInt
    let sessionIds = result.sessionProgress.map(\.recordId)
    let entityId = sessionIds.count == 1 ? String(sessionIds[0]) : sessionIds.map(String.init).joined(separator: ",")
    ObsLog.drills.info(
        "CLI review-drills-grade graded count=\(result.gradedCount) passed=\(result.passedCount) retry=\(result.retryCount) sessions=\(entityId, privacy: .public)"
    )
    persistCLIObsEvent(
        db: db, type: .drillGrade, entityType: "speaking_sessions", entityId: entityId.isEmpty ? nil : entityId, durationMs: durationMs,
        meta: [
            "graded_count": j(result.gradedCount), "passed_count": j(result.passedCount), "retry_count": j(result.retryCount),
            "drill_ids": j(result.drills.map(\.id)), "session_ids": j(sessionIds), "source": j("review-drills-grade"),
        ],
        warningLabel: "drill_grade"
    )
    try writeJSON(result)
}

private func parseOptionalStrictNumber(_ inp: JSONInput, key: String) throws -> Double? {
    guard let rawVal = inp.raw[key], !(rawVal is NSNull) else { return nil }
    guard let num = inp.dbl(key), num.isFinite else {
        throw CLIError.invalidArgument("Field '\(key)' must be a finite number.")
    }
    return num
}

private func parseOptionalStrictCriterion(_ inp: JSONInput, key: String) throws -> Double? {
    guard let num = try parseOptionalStrictNumber(inp, key: key) else { return nil }
    do { return try BandCalculator.validateCriterionScore(num) }
    catch { throw CLIError.invalidArgument("Field '\(key)': \(error.localizedDescription)") }
}

private func handleWritingReviewUpdate(args: [String]) throws {
    let flags = try CLIFlags.parse(
        args: args, subcommand: "writing-review-update",
        valueFlags: ["db", "id", "input-file"], boolFlags: ["reset-drill-progress"]
    )
    guard let id = try flags.int64("id") else { throw CLIError.invalidArgument("writing-review-update requires --id <id>") }
    let data = try readInputData(file: flags.str("input-file"))
    guard let rawJSON = String(data: data, encoding: .utf8) else { throw CLIError.invalidArgument("review_json input must be valid UTF-8") }
    guard let parsedObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw CLIError.invalidArgument("review_json must be a valid JSON object.")
    }
    let inp = JSONInput(raw: parsedObj)
    var scoreUpdate = DatabaseManager.WritingReviewScoreUpdate()
    if let rawStatus = parsedObj["status"], !(rawStatus is NSNull) {
        guard let s = rawStatus as? String, let parsed = WritingStatus(rawValue: trim(s).lowercased()) else {
            throw CLIError.invalidArgument("Field 'status' must be 'submitted' or 'graded'.")
        }
        scoreUpdate.status = parsed
    }
    scoreUpdate.trScore = try parseOptionalStrictCriterion(inp, key: "tr_score")
    scoreUpdate.ccScore = try parseOptionalStrictCriterion(inp, key: "cc_score")
    scoreUpdate.lrScore = try parseOptionalStrictCriterion(inp, key: "lr_score")
    scoreUpdate.graScore = try parseOptionalStrictCriterion(inp, key: "gra_score")
    scoreUpdate.bandOverall = try parseOptionalStrictNumber(inp, key: "band_overall")
    let drills: [ReviewDrillDraft]? = (parsedObj.keys.contains("review_drills") && !(parsedObj["review_drills"] is NSNull))
        ? try decodeReviewDrillDrafts(from: parsedObj["review_drills"], fieldName: "review_drills") : nil
    let metaKeys: Set<String> = ["review_drills", "status", "tr_score", "cc_score", "lr_score", "gra_score", "band_overall"]
    let hasMetaKeys = !metaKeys.isDisjoint(with: parsedObj.keys)
    var stripped = parsedObj
    for k in metaKeys { stripped.removeValue(forKey: k) }
    let effectiveReviewJSON: String?
    if parsedObj.keys.contains("review") {
        stripped.removeValue(forKey: "review")
        guard stripped.isEmpty else {
            throw CLIError.invalidArgument("Provide either wrapped 'review' or top-level review fields, not both.")
        }
        if parsedObj["review"] is NSNull {
            effectiveReviewJSON = nil
        } else if let revObj = parsedObj["review"] as? [String: Any] {
            effectiveReviewJSON = String(
                data: try JSONSerialization.data(withJSONObject: revObj, options: [.sortedKeys, .withoutEscapingSlashes]),
                encoding: .utf8
            ) ?? "{}"
        } else {
            throw CLIError.invalidArgument("Field 'review' must be a JSON object.")
        }
    } else if hasMetaKeys {
        if stripped.isEmpty {
            effectiveReviewJSON = nil
        } else {
            effectiveReviewJSON = String(
                data: try JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys, .withoutEscapingSlashes]),
                encoding: .utf8
            ) ?? "{}"
        }
    } else {
        effectiveReviewJSON = rawJSON
    }
    let db = try flags.openDB()
    let activeScores: DatabaseManager.WritingReviewScoreUpdate? = scoreUpdate.hasAnyField ? scoreUpdate : nil
    let drillSync: ReviewDrillSyncResult?
    if let drills {
        drillSync = try executeStrictDrillOp(
            db: db, target: .writingSubmission(id), drills: drills, strict: true,
            sourceCommand: "writing-review-update", extractSync: { $0 }
        ) {
            try db.updateWritingReview(
                id: id, reviewJSON: effectiveReviewJSON, scores: activeScores, drills: drills,
                strictDrills: true, resetDrillProgress: flags.flag("reset-drill-progress")
            )
        }
    } else {
        try db.updateWritingReview(id: id, reviewJSON: effectiveReviewJSON, scores: activeScores)
        drillSync = nil
    }
    guard let updated = try db.fetchWritingSubmission(id: id) else {
        throw CLIError.invalidArgument("Writing submission \(id) not found after update")
    }
    let info = writingInspectInfo(updated)
    try writeObj([
        "id": j(id), "updated": j(true), "status": j(updated.status.rawValue),
        "band_overall": jo(updated.bandOverall),
        "tr_score": jo(updated.trScore), "cc_score": jo(updated.ccScore),
        "lr_score": jo(updated.lrScore), "gra_score": jo(updated.graScore),
        "has_review_json": j(info.hasReview), "review_source": j(info.source),
        "alignment_errors": j(info.errors), "review_drills_sync": jo(drillSync),
    ])
}

private func handleSpeakingReviewUpdate(args: [String]) throws {
    let flags = try CLIFlags.parse(
        args: args, subcommand: "speaking-review-update",
        valueFlags: ["db", "id", "input-file"], boolFlags: ["strict", "reset-drill-progress"]
    )
    guard let targetId = try flags.int64("id") else { throw CLIError.invalidArgument("speaking-review-update requires --id <id>") }
    let data = try readInputData(file: flags.str("input-file"))
    let rawInput = try JSONInput.parse(data), rawTurns = rawInput.dicts("turns")
    _ = try parseOptionalStrictNumber(rawInput, key: "band_overall")
    for key in ["fc_score", "lr_score", "gra_score", "p_score"] {
        _ = try parseOptionalStrictCriterion(rawInput, key: key)
    }
    if let revDict = rawInput.dict("review") {
        for c in revDict.dicts("criteria") {
            let code = c.str("code") ?? "?"
            if let scoreVal = c.raw["score"], !(scoreVal is NSNull) {
                guard let num = c.dbl("score"), num.isFinite else {
                    throw CLIError.invalidArgument("Field 'review.criteria[\(code)].score' must be a finite number.")
                }
                do { try BandCalculator.validateCriterionScore(num) }
                catch { throw CLIError.invalidArgument("Field 'review.criteria[\(code)].score': \(error.localizedDescription)") }
            }
        }
    }
    var domain = try cliJSONDecoder.decode(SpeakingSessionReviewUpdate.self, from: data)
    let drills: [ReviewDrillDraft]? = (rawInput.raw.keys.contains("review_drills") && !(rawInput.raw["review_drills"] is NSNull))
        ? try decodeReviewDrillDrafts(from: rawInput.raw["review_drills"], fieldName: "review_drills") : nil
    let db = try flags.openDB()
    let preflight = try db.preflightSpeakingReviewUpdate(sessionId: targetId, update: domain)
    let preparedAudioSlots = try AudioIngestor.prepareSlots(rawTurns: rawTurns, turns: domain.turns)
    let hasAudioToIngest = !preparedAudioSlots.isEmpty
    if flags.flag("strict") && !preflight.isEmpty {
        throw CLIError.strictAlignmentFailed(
            message: "Strict alignment validation failed: \(preflight.joined(separator: "; "))",
            alignmentErrors: preflight, targetType: "speaking_session", recordId: targetId
        )
    }
    if let drills, hasAudioToIngest {
        let drillPreflight = try db.preflightReviewDrills(target: .speakingSession(targetId), drills: drills)
        if !drillPreflight.isEmpty {
            throw CLIError.strictAlignmentFailed(
                message: "Review drill alignment validation failed (\(drillPreflight.count) error(s)): " + drillPreflight.joined(separator: "; "),
                alignmentErrors: drillPreflight, targetType: "speaking_session", recordId: targetId
            )
        }
    }
    var audio = AudioIngestor(store: db.attachmentStore)
    try audio.ingestBatch(preparedAudioSlots, into: &domain.turns)
    let res: SpeakingReviewUpdateResult
    let drillSync: ReviewDrillSyncResult?
    if let drills {
        let combined = try executeStrictDrillOp(
            db: db, target: .speakingSession(targetId), drills: drills, strict: true,
            sourceCommand: "speaking-review-update", extractSync: \.drillSync
        ) {
            try db.updateSpeakingReviewWithDrills(
                sessionId: targetId, update: domain, drills: drills,
                strictDrills: true, resetDrillProgress: flags.flag("reset-drill-progress")
            )
        }
        res = combined.review
        drillSync = combined.drillSync
    } else {
        res = try db.updateSpeakingReview(sessionId: targetId, update: domain)
        drillSync = nil
    }
    let inspected = speakingInspectInfo(session: res.session, turns: res.turns, store: db.attachmentStore)
    try writeObj([
        "id": j(targetId), "updated": j(true), "status": j(res.session.status.rawValue),
        "band_overall": jo(res.session.bandOverall),
        "fc_score": jo(res.session.fcScore), "lr_score": jo(res.session.lrScore),
        "gra_score": jo(res.session.graScore), "p_score": jo(res.session.pScore),
        "turns_updated": j(res.turnsUpdated), "has_review_json": j(inspected.hasReview),
        "alignment_errors": j(inspected.errors), "ingested_audio_paths": j(audio.ingested), "review_drills_sync": jo(drillSync),
    ])
}

private func handleObsRecordBatch(args: [String]) throws {
    let flags = try CLIFlags.parse(args: args, subcommand: "obs-record-batch", valueFlags: ["db"])
    let inp = try JSONInput.fromStdin(), db = try flags.openDB()
    _ = try db.fetchSettings()
    let epochBefore = db.currentMutationEpoch
    let recorder = ObservabilityRecorder(
        database: db, sessionId: inp.str("session_id") ?? UUID().uuidString.lowercased(),
        flushBatchSize: inp.int("flush_batch_size") ?? 20, flushIntervalSeconds: inp.dbl("flush_interval_sec") ?? 8.0,
        maxBufferedItems: inp.int("max_buffered_items") ?? 4096
    )
    for ev in inp.dicts("ui_events") {
        recorder.recordUIEvent(.init(
            sessionId: ev.str("session_id") ?? "", ts: ev.str("ts") ?? "", rawEventType: try ev.reqStr("event_type"),
            entityType: ev.str("entity_type"), entityId: ev.str("entity_id"),
            durationMs: ev.int("duration_ms"), metaJSON: ev.str("meta_json"),
            source: ev.str("source") ?? "native", surface: ev.str("surface") ?? "",
            controlId: ev.str("control_id") ?? "", traceId: ev.str("trace_id")
        ))
    }
    for ie in inp.dicts("input_events") {
        recorder.recordInputEvent(.init(
            sessionId: ie.str("session_id") ?? "", ts: ie.str("ts") ?? "",
            source: ie.str("source") ?? "native", surface: ie.str("surface") ?? "",
            fieldName: ie.str("field_name") ?? "", action: ie.str("action") ?? "submit",
            entityType: ie.str("entity_type") ?? "", entityId: ie.str("entity_id") ?? "",
            trigger: ie.str("trigger") ?? "", contentText: ie.str("content_text") ?? "",
            previousText: ie.str("previous_text"), contentHash: ie.str("content_hash") ?? "",
            outcome: ie.str("outcome") ?? "", metaJSON: ie.str("meta_json")
        ))
    }
    var acceptedAudio = 0, droppedAudio = 0
    for sp in inp.dicts("audio_spans") {
        let ok = recorder.recordAudioSpan(.init(
            sessionId: sp.str("session_id") ?? "", ts: sp.str("ts") ?? "", logId: try sp.reqInt64("log_id"),
            partIndex: try sp.reqInt("part_index"), startSec: try sp.reqDbl("start_sec"), endSec: try sp.reqDbl("end_sec"),
            playbackRate: sp.dbl("playback_rate") ?? 1.0, trigger: try sp.reqStr("trigger"),
            skill: sp.str("skill"), entityType: sp.str("entity_type"), entityId: try parseOptionalJSONInt64(sp, key: "entity_id"),
            speakingTurnId: try parseOptionalJSONInt64(sp, key: "speaking_turn_id"),
            reviewDrillId: try parseOptionalJSONInt64(sp, key: "review_drill_id"),
            barSurface: sp.str("bar_surface") ?? "", trackKind: sp.str("track_kind") ?? "",
            audioTakeId: try parseOptionalJSONInt64(sp, key: "audio_take_id"),
            audioLocalPath: sp.str("audio_local_path") ?? "", playSessionId: sp.str("play_session_id") ?? "",
            trackDurationSec: sp.dbl("track_duration_sec"), wallListenedMs: sp.int("wall_listened_ms"),
            endReason: sp.str("end_reason") ?? "", coverageRatio: sp.dbl("coverage_ratio"),
            coordSpace: sp.str("coord_space") ?? ObsAudioPlaySpanDraft.coordSpaceAbsolute
        ))
        if ok { acceptedAudio += 1 } else { droppedAudio += 1 }
    }
    for ae in inp.dicts("audio_events") {
        recorder.recordAudioEvent(.init(
            sessionId: ae.str("session_id") ?? "", ts: ae.str("ts") ?? "",
            playSessionId: ae.str("play_session_id") ?? "", source: ae.str("source") ?? "native",
            skill: ae.str("skill") ?? "", barSurface: ae.str("bar_surface") ?? "",
            entityType: ae.str("entity_type") ?? "", entityId: try parseOptionalJSONInt64(ae, key: "entity_id") ?? 0,
            speakingTurnId: try parseOptionalJSONInt64(ae, key: "speaking_turn_id"),
            reviewDrillId: try parseOptionalJSONInt64(ae, key: "review_drill_id"),
            trackKind: ae.str("track_kind") ?? "", audioTakeId: try parseOptionalJSONInt64(ae, key: "audio_take_id"),
            audioLocalPath: ae.str("audio_local_path") ?? "", rawAction: try ae.reqStr("action"),
            fromSec: ae.dbl("from_sec"), toSec: ae.dbl("to_sec"), deltaSec: ae.dbl("delta_sec"),
            trackDurationSec: ae.dbl("track_duration_sec"), fromRate: ae.dbl("from_rate"), toRate: ae.dbl("to_rate"),
            wasPlaying: ae.bool("was_playing"), trigger: ae.str("trigger") ?? "",
            endReason: ae.str("end_reason") ?? "", metaJSON: ae.str("meta_json")
        ))
    }
    for r in inp.dicts("capture_runs") {
        let outcome = try parseEnum(trim(try r.reqStr("outcome")).lowercased(), ObsCaptureOutcome.init(rawValue:), label: "outcome")
        recorder.recordCaptureRun(.init(
            runId: r.str("run_id") ?? "", sessionId: r.str("session_id") ?? "", ts: r.str("ts") ?? "",
            sourceUrl: try r.reqStr("source_url"), pageKind: try r.reqStr("page_kind"),
            captureFingerprint: r.str("capture_fingerprint"), outcome: outcome,
            parseMs: r.dbl("parse_ms") ?? 0, mediaMs: r.dbl("media_ms") ?? 0, dbMs: r.dbl("db_ms") ?? 0,
            payloadBytes: r.int("payload_bytes") ?? 0, errorCode: r.str("error_code"), errorDetail: r.str("error_detail"),
            rawCaptureId: r.int64("raw_capture_id"), qualityJSON: r.str("quality_json"), anomaliesJSON: r.str("anomalies_json"),
            richnessBefore: r.int("richness_before"), richnessAfter: r.int("richness_after"), metaJSON: r.str("meta_json"),
            savedLogID: r.int64("saved_log_id"), targetTable: r.str("target_table"),
            attemptGroupID: r.str("attempt_group_id"), parseSource: r.str("parse_source")
        ))
    }
    for s in inp.dicts("perf_samples") {
        let kind = try parseEnum(trim(try s.reqStr("sample_kind")).lowercased(), ObsPerfSampleKind.init(rawValue:), label: "sample_kind")
        recorder.recordPerfSample(.init(
            sessionId: s.str("session_id") ?? "", ts: s.str("ts") ?? "", sampleKind: kind,
            metricName: try s.reqStr("metric_name"), value: try s.reqDbl("value"),
            unit: try s.reqStr("unit"), metaJSON: s.str("meta_json")
        ))
    }
    for sp in inp.dicts("spans") {
        let attrs = sp.dict("attributes").map { d in
            d.raw.reduce(into: [String: String]()) { acc, pair in
                if let sv = pair.value as? String { acc[pair.key] = sv }
                else if let nv = pair.value as? NSNumber { acc[pair.key] = nv.stringValue }
            }
        }
        recorder.recordSpan(ObsCompletedSpan(
            trace_id: sp.str("trace_id") ?? ObsTraceID.newTraceId(), span_id: sp.str("span_id") ?? ObsTraceID.newSpanId(),
            parent_span_id: sp.str("parent_span_id"), name: try sp.reqStr("name"),
            kind: sp.str("kind") ?? ObsSpanKind.custom.rawValue, status: sp.str("status") ?? ObsSpanStatus.ok.rawValue,
            started_at: sp.str("started_at") ?? ObsTimestamp.nowISO8601(), duration_ms: try sp.reqDbl("duration_ms"),
            attributes: attrs
        ), metricName: sp.str("metric_name"), persistPerfSample: sp.bool("persist_perf_sample") ?? true)
    }
    let stopped = OSAllocatedUnfairLock(initialState: false), group = DispatchGroup()
    if inp.bool("concurrent_readers") ?? false {
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while !stopped.withLock({ $0 }) {
                    _ = try? db.fetchSettings()
                    _ = db.databaseChangeToken()
                    usleep(500)
                }
            }
        }
    }
    let waitMs = inp.int("wait_ms_before_flush") ?? 0, skipFlush = inp.bool("skip_explicit_flush") ?? false
    let result = runAsyncSync { () -> (before: ObservabilityRecorderStats, flushed: Int, after: ObservabilityRecorderStats) in
        if waitMs > 0 { try? await Task.sleep(for: .milliseconds(waitMs), clock: .suspending) }
        let before = await recorder.stats()
        return (before, skipFlush ? 0 : await recorder.flushNow(), await recorder.stats())
    }
    stopped.withLock { $0 = true }
    group.wait()
    _ = try db.fetchSettings()
    guard let res = result else { throw CLIError.invalidArgument("Failed to collect recorder stats") }
    try writeObj([
        "session_id": j(recorder.sessionId), "accepted_audio_spans": j(acceptedAudio), "dropped_audio_spans": j(droppedAudio),
        "flushed_by_explicit_call": j(res.flushed), "stats_before_flush": j(res.before), "stats_after_flush": j(res.after),
        "mutation_epoch_before": j(epochBefore), "mutation_epoch_after": j(db.currentMutationEpoch),
    ])
}

private struct CLICommandSpec: Encodable {
    let name: String, aliases: [String], category: String, mode: String, read_only: Bool, flags: [String], stdin: String, description: String
    init(_ name: String, aliases: [String] = [], category: String, mode: String, flags: [String] = [], stdin: String = "none", description: String) {
        (self.name, self.aliases, self.category, self.mode, self.read_only, self.flags, self.stdin, self.description) =
            (name, aliases, category, mode, mode != "read_write", flags, stdin, description)
    }
}

private let cliCommandCatalog: [CLICommandSpec] = [
    .init("help", aliases: ["--help", "-h"], category: "meta", mode: "stateless", flags: ["--command <name>", "[<subcommand>]"],
          description: "Output structured JSON catalog of all ielts-cli subcommands, modes, and flags."),
    .init("db-health", category: "observability", mode: "read_only", flags: ["--db <path>"],
          description: "Run read-only SQLite health report: quick_check, foreign_key_check, file/WAL/SHM sizes, dbstat table usage, obs_* share, raw_captures status distribution, and runtime_metrics."),
    .init("db-backup", category: "observability", mode: "read_write", flags: ["--db <path>", "--out-dir <dir>", "--keep <N>", "--prefix <name>"],
          description: "Open source SQLite database read-only and create a single-file WAL-safe backup snapshot with attachments manifest and rolling retention."),
    .init("db-verify-backup", category: "observability", mode: "read_only", flags: ["--backup <path>"],
          description: "Verify a SQLite backup snapshot via PRAGMA quick_check, foreign_key_check, required schema tables, and sidecar attachments manifest validation."),
    .init("agy-lint", category: "observability", mode: "read_only", flags: ["--db <path>"],
          description: "Read-only validator checking JSON integrity, required fields, enums, alignment, and anchor bounds across all study and review tables."),
    .init("db-stats", category: "observability", mode: "read_only", flags: ["--db <path>", "--skill <skill>", "--only-wrong", "--error-code <code>", "--preferred-log-id <id>"], stdin: "optional",
          description: "Read-only backfill count, clip consolidation count, and first matching log id."),
    .init("obs-audit", category: "observability", mode: "read_only", flags: ["--db <path>", "--limit <n>", "--since <iso>", "--until <iso>", "--session-id <id>"],
          description: "Read-only capture quality audit across obs_capture_runs with SQL-pushed issue filtering."),
    .init("obs-summary", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso|all>", "--until <iso>", "--session-id <id>", "--top <n>"],
          description: "Read-only summary of UI events, listening audio replay heat, capture run metrics (default last 30d unless --since all or --session-id), input/audio event counts, optional review_drills_summary, and optional ux_telemetry."),
    .init("obs-perf", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso|all>", "--until <iso>", "--session-id <id>", "--kind <launch|fluidity|memory|cpu|energy|disk|stability|database|capture|cache|trace>", "--metric <name>", "--live-sample"],
          description: "Read-only aggregated obs_perf_samples report (default last 30d unless --since all or --session-id) with optional live ielts-cli process sample."),
    .init("obs-slo", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso|all>", "--until <iso>", "--session-id <id>"],
          description: "Read-only SLO budget evaluation (default last 30d unless --since all or --session-id), p50/p95/p99 latency highlights, capture dedup/success rates, cache hit rates, recorder drop counters, and SQLite/WAL health."),
    .init("obs-trace", category: "observability", mode: "read_only", flags: ["--db <path>", "--trace-id <id>", "--limit <n>"],
          description: "Read-only chronological trace timeline correlating UI events, perf spans, and capture runs sharing a trace_id."),
    .init("obs-events", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso>", "--until <iso>", "--session-id <id>", "--event-type <type>", "--trace-id <id>", "--source <src>", "--surface <surface>", "--control-id <id>", "--limit <n>"],
          description: "Read-only drill-down query for obs_ui_events with optional event_type, trace_id, source, surface, and control_id filters."),
    .init("obs-inputs", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso>", "--until <iso>", "--session-id <id>", "--source <src>", "--surface <surface>", "--field-name <name>", "--action <action>", "--entity-type <type>", "--entity-id <id>", "--limit <n>"],
          description: "Read-only drill-down query for obs_input_events recording submitted/edited learning content."),
    .init("obs-audio-events", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso>", "--until <iso>", "--session-id <id>", "--play-session-id <id>", "--skill <skill>", "--bar-surface <surface>", "--entity-type <type>", "--entity-id <id>", "--speaking-turn-id <id>", "--review-drill-id <id>", "--action <action>", "--limit <n>"],
          description: "Read-only drill-down query for obs_audio_events tracking audio player bar interactions."),
    .init("speaking-takes", category: "observability", mode: "read_only", flags: ["--db <path>", "--speaking-session-id <id>", "--speaking-turn-id <id>", "--review-drill-id <id>", "--source-kind <kind>", "--active-only", "--limit <n>"],
          description: "Read-only query of append-only speaking_audio_takes history for captured and submitted speaking recordings."),
    .init("obs-runs", category: "observability", mode: "read_only", flags: ["--db <path>", "--since <iso>", "--until <iso>", "--session-id <id>", "--run-id <id>", "--outcome <outcome>", "--attempt-group-id <id>", "--limit <n>"],
          description: "Read-only drill-down query for obs_capture_runs."),
    .init("obs-sessions", category: "observability", mode: "read_only", flags: ["--db <path>", "--limit <n>"],
          description: "Read-only list of recent obs_sessions metadata records."),
    .init("obs-raw-capture", category: "observability", mode: "read_only", flags: ["--id <id>", "--db <path>"],
          description: "Read-only fetch of a raw_captures diagnostic snapshot and related capture run ids."),
    .init("obs-crash-reports", category: "observability", mode: "read_only", flags: ["--limit <n>", "--dir <path>", "--dsym <path>"],
          description: "Read-only scan of macOS .ips crash logs for IELTSWorkbench and ielts-cli with atos symbolication hints."),
    .init("obs-audit-draft", category: "observability", mode: "read_only", flags: ["--db <path>"], stdin: "required",
          description: "Audit a capture draft JSON payload; binds real DB-sibling AttachmentStore when --db is provided."),
    .init("obs-record-batch", category: "observability", mode: "read_write", flags: ["--db <path>"], stdin: "required",
          description: "Write a batch of UI events, audio spans, capture runs, and perf samples via ObservabilityRecorder."),
    .init("obs-prune", category: "observability", mode: "read_write", flags: ["--db <path>", "--ui-days <n>", "--perf-days <n>", "--audio-days <n>", "--capture-days <n>", "--input-days <n>", "--audio-events-days <n>", "--session-days <n>", "--max-ui-rows <n>", "--max-perf-rows <n>", "--max-audio-rows <n>", "--max-capture-rows <n>", "--max-input-rows <n>", "--max-audio-events-rows <n>", "--checkpoint"],
          description: "Manual opt-in retention pruning for obs_* tables (no-TTL by default: bare obs-prune deletes 0 rows; pass explicit positive day or max-row flags to prune) and optional PRAGMA wal_checkpoint(PASSIVE)."),
    .init("obs-prune-raw-captures", category: "observability", mode: "read_write", flags: ["--db <path>", "--older-than-days <n>", "--keep-latest-clean <n>"],
          description: "Prune payload_json of old clean raw_captures while preserving failed/anomalous/latest clean records."),
    .init("bench", category: "observability", mode: "read_write", flags: ["--db <path>", "--iterations <n>"],
          description: "Run synthetic or DB-backed performance and concurrent WAL read/write stress benchmarks."),
    .init("band", category: "scoring", mode: "stateless", stdin: "required", description: "Convert objective raw score to IELTS band score."),
    .init("overall", category: "scoring", mode: "stateless", stdin: "required", description: "Compute IELTS overall band from four skill scores (rounds .25/.75 up)."),
    .init("skill-band", category: "scoring", mode: "stateless", stdin: "required", description: "Compute IELTS writing/speaking single-skill band from integer criterion scores 0..9 (truncates down to 0.5 band)."),
    .init("dashboard-overall", category: "scoring", mode: "stateless", stdin: "required",
          description: "Compute dashboard overall (latest 3 same-test 4-skill sets) and per-skill recent-3 0.5-rounded bands from keyed records (or unkeyed skills)."),
    .init("trend-y-axis", category: "scoring", mode: "stateless", stdin: "required", description: "Compute trend chart Y-axis scale for band scores."),
    .init("classify-listening", category: "scoring", mode: "stateless", stdin: "required", description: "Classify listening question errors."),
    .init("answers-match", category: "scoring", mode: "stateless", stdin: "required", description: "Evaluate whether a user answer matches normalized IELTS answer variants."),
    .init("parse-capture", category: "capture", mode: "stateless", stdin: "required", description: "Parse raw Koolearn capture JSON payload into a structured draft."),
    .init("resolve-objective-result-url", category: "capture", mode: "stateless", stdin: "required", description: "Resolve Koolearn listening/reading result page URL from metadata."),
    .init("media-url-allowed", category: "capture", mode: "stateless", stdin: "required", description: "Check whether a media URL passes the Koolearn allowlist."),
    .init("validate-media-bytes", category: "capture", mode: "stateless", stdin: "required", description: "Validate media byte headers and infer attachment extension."),
    .init("clip-list", category: "clips", mode: "read_only", flags: ["--db <path>", "--skill <skill>", "--source-test <name>", "--unclassified", "--mastered <filter>", "--priority <filter>", "--sort <order>"], stdin: "optional",
          description: "Read-only query of study_clips with filters, grouping, and sorting."),
    .init("clip-upsert", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Insert or update a study_clips entry."),
    .init("clip-toggle-mastered", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Toggle mastered state for a study clip."),
    .init("clip-update-note", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Update note text for a study clip."),
    .init("clip-update-meaning", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Update meaning text for a study clip."),
    .init("clip-update-priority", category: "clips", mode: "read_write", flags: ["--db <path>", "--id <id>", "--priority <0|1|2|3|unrated|low|medium|high>"], stdin: "optional",
          description: "Update priority for a study clip."),
    .init("clip-update", category: "clips", mode: "read_write", flags: ["--db <path>", "--id <id>", "--note <text>", "--meaning <text>", "--priority <value>"], stdin: "optional",
          description: "Update note, meaning, and/or priority for a study clip."),
    .init("clip-record-recall", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Record a study clip recall sprint attempt."),
    .init("clip-sprint-queue", category: "clips", mode: "read_only", flags: ["--db <path>", "--skill <skill>", "--source-test <name>", "--unclassified", "--max-count <n>", "--now <ts>", "--include-early-cooldown"], stdin: "optional",
          description: "Read-only build of consolidation sprint queue for study clips."),
    .init("clip-mask-spoiler", category: "clips", mode: "stateless", stdin: "required", description: "Mask target phrase spoilers in context text."),
    .init("clip-eval-answer", category: "clips", mode: "stateless", stdin: "required", description: "Evaluate typed answer against expected clip text."),
    .init("clip-resolve-mode", category: "clips", mode: "read_only", flags: ["--db <path>"], stdin: "required", description: "Read-only resolution of consolidation mode and cloze metadata for a study clip."),
    .init("clip-delete", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Delete a study clip by id."),
    .init("clip-delete-matching", category: "clips", mode: "read_write", flags: ["--db <path>"], stdin: "required", description: "Delete study clips matching exact context, source, or writing submission scope."),
    .init("clip-resolve-display", category: "clips", mode: "stateless", stdin: "required", description: "Resolve UTF-16/Unicode highlight bounds for a study clip."),
    .init("phonetic-parse", category: "lexicon", mode: "stateless", stdin: "required", description: "Extract standard IPA pronunciation from dictionary definition text."),
    .init("dictionary-parse", category: "lexicon", mode: "stateless", stdin: "required", description: "Parse local dictionary definition and query candidates."),
    .init("dashboard-diagnostics", category: "practice", mode: "read_only", flags: ["--db <path>"], stdin: "optional", description: "Read-only fetch of dashboard diagnostic metrics across all four skills."),
    .init("dashboard-snapshot", category: "practice", mode: "read_only", flags: ["--db <path>", "--now <ts>"], stdin: "optional",
          description: "Read-only fetch of full dashboard snapshot including overall scores, trends, diagnostics, and closed-loop summary."),
    .init("practice-logs", category: "practice", mode: "read_only", flags: ["--db <path>", "--skill <skill>", "--include-archived"], stdin: "optional",
          description: "Read-only fetch of active practice_logs list optionally filtered by skill (pass --include-archived to include archived retakes)."),
    .init("capture-fingerprint-exists", category: "capture", mode: "read_only", flags: ["--db <path>"], stdin: "required", description: "Read-only check whether a capture fingerprint already exists in the database."),
    .init("capture-richness", category: "capture", mode: "read_only", flags: ["--db <path>"], stdin: "required", description: "Read-only fetch of persisted capture richness metadata for a fingerprint."),
    .init("save-capture", category: "capture", mode: "read_write", flags: ["--db <path>", "--allow-clear-guessed"], stdin: "required", description: "Parse and persist a Koolearn capture payload to the database."),
    .init("backfill-candidates", category: "capture", mode: "read_only", flags: ["--db <path>", "--skill <skill>"], stdin: "optional", description: "Read-only list of practice logs needing material backfill with resolved URLs."),
    .init("attachment-prune", category: "attachments", mode: "read_write", flags: ["--db <path>"], stdin: "optional", description: "Prune unreferenced orphan attachment files."),
    .init("attachment-index", category: "attachments", mode: "read_write", stdin: "required", description: "Manage attachment media URL index (save, save-file, record, lookup, protected)."),
    .init("writing-review-inspect", category: "review", mode: "read_only", flags: ["--db <path>", "--id <id>", "--include-archived"],
          description: "Read-only inspection of active writing submission(s) and structured review alignment (explicit --id also inspects archived rows; pass --include-archived for full list)."),
    .init("writing-review-update", category: "review", mode: "read_write", flags: ["--db <path>", "--id <id>", "--input-file <path>", "--reset-drill-progress"], stdin: "optional",
          description: "Update integer criterion scores (tr/cc/lr/gra_score 0..9, auto-deriving band_overall), status, and/or structured review JSON for a writing submission; optionally accepts top-level review_drills in the same transaction."),
    .init("speaking-review-inspect", category: "review", mode: "read_only", flags: ["--db <path>", "--id <id>", "--pending", "--include-archived"],
          description: "Read-only inspection of active speaking session(s), turns, audio cache presence, and alignment (explicit --id also inspects archived rows; pass --include-archived for full list)."),
    .init("speaking-review-update", category: "review", mode: "read_write", flags: ["--db <path>", "--id <id>", "--input-file <path>", "--strict", "--reset-drill-progress"], stdin: "optional",
          description: "Update integer criterion scores (fc/lr/gra/p_score 0..9, auto-deriving band_overall), structured speaking session review, optional audio files, and optional top-level review_drills atomically in the same transaction."),
    .init("review-drills-sync", category: "review", mode: "read_write", flags: ["--db <path>", "--input-file <path>", "--strict", "--reset-progress"], stdin: "optional",
          description: "Atomically validate and sync review_drills (cloze or spoken_retell) for a practice_log, writing_submission, or speaking_session, preserving passed/submitted progress unless --reset-progress is set."),
    .init("review-drills-inspect", category: "review", mode: "read_only", flags: ["--db <path>", "--skill <listening|reading|writing|speaking>", "--log-id <id>", "--writing-id <id>", "--speaking-id <id>", "--pending", "--submitted"],
          description: "Read-only inspection of review_drills progress, submitted recordings awaiting AGY grading (with speaking turn context and audio paths), alignment errors, and graded records missing drills."),
    .init("review-drills-grade", category: "review", mode: "read_write", flags: ["--db <path>", "--input-file <path>"], stdin: "optional",
          description: "Atomically grade submitted spoken_retell review_drills with user_transcript, agy_feedback, and passed verdict, emitting drill_grade telemetry."),
    .init("speaking-import", category: "review", mode: "read_write", flags: ["--db <path>", "--input-file <path>"], stdin: "optional", description: "Import a captured speaking draft and ingest associated audio files."),
    .init("review-switcher-inspect", category: "review", mode: "read_only", flags: ["--db <path>", "--segment <listening|reading|writing|speaking>", "--selected-id <id>"], description: "Read-only inspection of hierarchical review switcher menu nodes for a skill segment."),
]

private func handleHelp(args: [String], subcommand: String) throws {
    let f = try CLIFlags.parse(args: args, subcommand: subcommand, valueFlags: ["command"], allowPositional: true)
    if f.positionals.count > 1 { throw CLIError.invalidArgument("Unknown argument for \(subcommand): '\(f.positionals[1])'") }
    let filtered: [CLICommandSpec]
    if let raw = (f.str("command") ?? f.positionals.first).map(trim), !raw.isEmpty {
        let needle = raw.lowercased()
        filtered = cliCommandCatalog.filter { $0.name.lowercased() == needle || $0.aliases.contains { $0.lowercased() == needle } }
        guard !filtered.isEmpty else { throw CLIError.unknownSubcommand(raw) }
    } else {
        filtered = cliCommandCatalog
    }
    try writeObj([
        "cli": j("ielts-cli"), "usage": j("ielts-cli <subcommand> [flags]"),
        "command_count": j(filtered.count), "commands": j(filtered),
        "notes": j([
            "All subcommands emit JSON on stdout; errors emit {\"error\":\"...\"} on stderr with non-zero exit code.",
            "Read-only subcommands open SQLite with SQLITE_OPEN_READONLY + PRAGMA query_only=ON and never create or migrate database files.",
        ]),
    ])
}

private func liveSampleJSON(_ s: RuntimePerfSnapshot) -> JSONVal {
    var obj: [String: JSONVal] = [
        "process": j("ielts-cli"), "pid": j(Int(getpid())), "timestamp": j(s.timestamp), "checkpoint": j(s.checkpoint),
        "thermal_state_label": j(s.thermal_state_label), "phys_footprint_bytes": j(s.phys_footprint_bytes),
        "compressed_bytes": j(s.compressed_bytes), "resident_size_bytes": j(s.resident_size_bytes),
        "peak_footprint_bytes": j(s.peak_footprint_bytes), "logical_writes_bytes": j(s.logical_writes_bytes),
        "diskio_bytes_written": j(s.diskio_bytes_written), "pkg_idle_wakeups": j(s.pkg_idle_wakeups),
        "interrupt_wakeups": j(s.interrupt_wakeups), "thread_count": j(s.thread_count),
        "thermal_state": j(s.thermal_state), "user_time_ms": j(s.user_time_ms), "system_time_ms": j(s.system_time_ms),
    ]
    if let v = s.disk_writes_delta_bytes { obj["disk_writes_delta_bytes"] = j(v) }
    if let v = s.webkit_phys_footprint_bytes { obj["webkit_phys_footprint_bytes"] = j(v) }
    if let v = s.active_cpu_pct { obj["active_cpu_pct"] = j(v) }
    if let v = s.idle_wakeups_per_s { obj["idle_wakeups_per_s"] = j(v) }
    if let v = s.vm_probe_failed { obj["vm_probe_failed"] = j(v) }
    if let v = s.rusage_probe_failed { obj["rusage_probe_failed"] = j(v) }
    if let v = s.thread_probe_failed { obj["thread_probe_failed"] = j(v) }
    if let v = s.child_probe_status { obj["child_probe_status"] = j(v.rawValue) }
    if let v = s.child_probe_failed_count { obj["child_probe_failed_count"] = j(v) }
    return .object(obj)
}

private func handleDbBackup(args: [String]) throws {
    let f = try CLIFlags.parse(args: args, subcommand: "db-backup", valueFlags: ["db", "out-dir", "keep", "prefix"])
    let keepCount = try f.int("keep", min: 0) ?? 7
    let prefix = f.str("prefix").map(trim).flatMap { $0.isEmpty ? nil : $0 } ?? "ielts-backup"
    let db = try f.openDB(readOnly: true)
    let snapshot = try db.createBackupSnapshot(
        toDirectory: expandOptionalPath(f.str("out-dir")),
        prefix: prefix,
        keepCount: keepCount
    )
    try writeJSON(snapshot)
}

private func handleDbVerifyBackup(args: [String]) throws {
    let f = try CLIFlags.parse(args: args, subcommand: "db-verify-backup", valueFlags: ["backup"], allowPositional: true)
    if f.positionals.count > 1 {
        throw CLIError.invalidArgument("Unknown argument for db-verify-backup: '\(f.positionals[1])'")
    }
    guard let backupPath = expandOptionalPath(f.str("backup") ?? f.positionals.first) else {
        throw CLIError.invalidArgument("db-verify-backup requires --backup <path>")
    }
    let result = try DatabaseManager.verifyBackupSnapshot(at: backupPath)
    try writeJSON(result)
    if !result.ok {
        let firstErr = ObsSanitizer.sanitizeText(result.errors.first ?? "backup verification failed", maxLength: 256)
        ObsLog.cli.error(
            "CLI command=db-verify-backup failed check ok=false errors=\(result.errors.count) missing_tables=\(result.missing_tables.count) fk_violations=\(result.foreign_key_violations) duration_ms=\(cliContext.elapsedMs()) detail=\(firstErr, privacy: .public)"
        )
        exit(1)
    }
}

private func handleAgyLint(args: [String]) throws {
    let f = try CLIFlags.parse(args: args, subcommand: "agy-lint", valueFlags: ["db"])
    let db = try f.openDB(readOnly: true)
    let report = try db.runAgyLint()
    try writeJSON(report)
    if !report.ok {
        let firstIssue = ObsSanitizer.sanitizeText(report.issues.first?.message ?? "agy-lint reported errors", maxLength: 256)
        ObsLog.cli.error(
            "CLI command=agy-lint failed check ok=false error_count=\(report.error_count) warning_count=\(report.warning_count) issues=\(report.issues.count) duration_ms=\(cliContext.elapsedMs()) detail=\(firstIssue, privacy: .public)"
        )
        exit(1)
    }
}

private func handleDbHealth(args: [String]) throws {
    let f = try CLIFlags.parse(args: args, subcommand: "db-health", valueFlags: ["db"])
    let db = try f.openDB(readOnly: true), report = try db.fetchDatabaseHealth(), rt = db.runtimeMetrics()
    let totalRows = report.tables.reduce(Int64(0)) { $0 + $1.row_count }
    let obsTables = report.tables.filter { $0.name.hasPrefix("obs_") }
    let trajectoryTables = obsTables.filter { $0.name != "obs_perf_samples" }
    let perfTables = obsTables.filter { $0.name == "obs_perf_samples" }
    let obsRows = obsTables.reduce(Int64(0)) { $0 + $1.row_count }
    let trajectoryRows = trajectoryTables.reduce(Int64(0)) { $0 + $1.row_count }
    let perfRows = perfTables.reduce(Int64(0)) { $0 + $1.row_count }
    let obsRowRatio = totalRows > 0 ? roundScale(Double(obsRows) / Double(totalRows)) : 0.0
    let dbstatAvailable = report.tables.contains { $0.approx_bytes != nil }
    let totalTableBytes: Int64? = dbstatAvailable ? report.tables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : nil
    let obsTableBytes: Int64? = dbstatAvailable ? obsTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : nil
    let trajectoryBytes: Int64? = dbstatAvailable ? trajectoryTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : nil
    let perfBytes: Int64? = dbstatAvailable ? perfTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : nil
    let obsBytesRatio = totalTableBytes.map { $0 > 0 ? roundScale(Double(obsTableBytes ?? 0) / Double($0)) : 0.0 }
    let walToDbRatio = report.db_file_bytes > 0 ? roundScale(Double(report.wal_file_bytes) / Double(report.db_file_bytes)) : 0.0
    try writeObj([
        "database_path": j(report.database_path), "is_read_only": j(report.is_read_only),
        "journal_mode": j(report.journal_mode), "user_version": j(report.user_version), "schema_version": jo(report.schema_version),
        "page_size": j(report.page_size), "page_count": j(report.page_count), "freelist_count": j(report.freelist_count),
        "db_file_bytes": j(report.db_file_bytes), "wal_file_bytes": j(report.wal_file_bytes), "shm_file_bytes": j(report.shm_file_bytes),
        "total_file_bytes": j(report.db_file_bytes + report.wal_file_bytes + report.shm_file_bytes), "wal_to_db_ratio": j(walToDbRatio),
        "quick_check_ok": j(report.quick_check_ok), "quick_check_messages": j(report.quick_check_messages),
        "quick_check": ["ok": j(report.quick_check_ok), "messages": j(report.quick_check_messages)],
        "foreign_key_violations": j(report.foreign_key_violations),
        "foreign_key_check": ["ok": j(report.foreign_key_violations == 0), "violations": j(report.foreign_key_violations)],
        "tables": j(report.tables),
        "obs_storage": [
            "table_count": j(report.tables.count), "obs_table_count": j(obsTables.count),
            "total_rows": j(totalRows), "obs_rows": j(obsRows), "obs_row_ratio": j(obsRowRatio),
            "obs_trajectory_rows": j(trajectoryRows), "obs_perf_rows": j(perfRows),
            "dbstat_available": j(dbstatAvailable), "total_table_bytes": jo(totalTableBytes),
            "obs_table_bytes": jo(obsTableBytes), "obs_trajectory_bytes": jo(trajectoryBytes),
            "obs_perf_bytes": jo(perfBytes), "obs_bytes_ratio": jo(obsBytesRatio),
            "no_ttl_enabled": j(true),
        ],
        "obs_row_ratio": j(obsRowRatio), "obs_bytes_ratio": jo(obsBytesRatio),
        "raw_captures_by_status": j(report.raw_captures_by_status),
        "db_busy_retries": j(report.db_busy_retries), "slow_query_count": j(report.slow_query_count),
        "runtime_metrics": j(rt), "wal_within_budget": j(report.wal_file_bytes <= 2_097_152),
        "obs_within_budget": j(true),
    ])
}

private func isRegularFile(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
}

private func shellQuoteIfNeeded(_ value: String) -> String {
    guard value.contains(where: { $0.isWhitespace || "'\"$()".contains($0) }) else { return value }
    return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func resolveDsymDwarfPath(binaryName: String, customDsym: String?) -> (path: String, exists: Bool) {
    if let customDsym {
        let std = URL(filePath: customDsym, directoryHint: .inferFromPath).standardizedFileURL
        let candidate = (customDsym.contains("/Contents/Resources/DWARF/") || isRegularFile(std.path(percentEncoded: false)))
            ? std.path(percentEncoded: false)
            : std.appending(path: "Contents/Resources/DWARF/\(binaryName)", directoryHint: .notDirectory).path(percentEncoded: false)
        return (candidate, isRegularFile(candidate))
    }
    let cwd = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory).standardizedFileURL
    for base in [cwd, cwd.deletingLastPathComponent()] {
        for suffix in ["dist/\(binaryName).app.dSYM", "dist/\(binaryName).dSYM"] {
            let dwarf = base.appending(path: "\(suffix)/Contents/Resources/DWARF/\(binaryName)", directoryHint: .notDirectory).path(percentEncoded: false)
            if isRegularFile(dwarf) { return (dwarf, true) }
        }
    }
    let fallback = binaryName == "IELTSWorkbench"
        ? "dist/IELTSWorkbench.app.dSYM/Contents/Resources/DWARF/IELTSWorkbench"
        : "<dSYM>/Contents/Resources/DWARF/\(binaryName)"
    return (fallback, false)
}

private func parseIPSCrashReport(fileURL: URL, fileSize: Int64, customDsym: String?) -> JSONVal {
    let fileName = fileURL.lastPathComponent
    func failEntry(_ message: String) -> JSONVal {
        ["file_name": j(fileName), "file_path": j(fileURL.path(percentEncoded: false)), "file_size_bytes": j(fileSize), "parse_error": j(message)]
    }
    guard let data = try? Data(contentsOf: fileURL), let text = String(data: data, encoding: .utf8) else {
        return failEntry("Unable to read UTF-8 contents of crash report.")
    }
    let nl = text.firstIndex(of: "\n")
    let headerText = trim(nl.map { String(text[..<$0]) } ?? text)
    let payloadText = trim(nl.map { String(text[text.index(after: $0)...]) } ?? "")
    guard let hData = headerText.data(using: .utf8), let header = try? JSONInput.parse(hData) else {
        return failEntry("Invalid JSON header on first line of .ips file.")
    }
    let payload: JSONInput
    if payloadText.isEmpty {
        payload = JSONInput(raw: [:])
    } else if let pData = payloadText.data(using: .utf8), let parsed = try? JSONInput.parse(pData) {
        payload = parsed
    } else {
        return failEntry("Invalid JSON payload body in .ips file.")
    }
    let procName = payload.nonEmptyStr("procName") ?? header.nonEmptyStr("app_name") ?? header.nonEmptyStr("name") ?? ""
    let captureTime = payload.nonEmptyStr("captureTime") ?? header.nonEmptyStr("timestamp") ?? ""
    let incidentId = payload.nonEmptyStr("incident") ?? header.nonEmptyStr("incident_id")
    let sliceUUID = header.nonEmptyStr("slice_uuid"), cpuType = payload.nonEmptyStr("cpuType")

    struct IPSImage { let index: Int, name: String, path: String, arch: String, uuid: String, base: UInt64, size: UInt64 }
    let images: [IPSImage] = payload.dicts("usedImages").enumerated().map { idx, img in
        IPSImage(index: idx, name: img.nonEmptyStr("name") ?? "", path: img.nonEmptyStr("path") ?? "",
                 arch: img.nonEmptyStr("arch") ?? "", uuid: img.nonEmptyStr("uuid") ?? "",
                 base: img.uint64("base") ?? 0, size: img.uint64("size") ?? 0)
    }
    let primaryImage: IPSImage? = sliceUUID.flatMap { s in images.first { $0.base > 0 && $0.uuid.lowercased() == s.lowercased() } }
        ?? (!procName.isEmpty ? images.first { $0.base > 0 && $0.name.lowercased() == procName.lowercased() } : nil)
        ?? images.first { $0.base > 0 }

    let threads = payload.dicts("threads")
    let faultingIdx = payload.int("faultingThread") ?? threads.firstIndex { $0.bool("triggered") == true }
    let faultingThread = faultingIdx.flatMap { ($0 >= 0 && $0 < threads.count) ? threads[$0] : nil }
    let rawFrames = faultingThread?.dicts("frames") ?? []
    var parsedFrames: [JSONVal] = [], binaryAddresses: [String] = [], seenAddrs = Set<String>()
    parsedFrames.reserveCapacity(min(rawFrames.count, 16))

    for (frameIdx, frame) in rawFrames.enumerated() {
        let imgIdx = frame.int("imageIndex"), imgOffset = frame.uint64("imageOffset")
        let img = imgIdx.flatMap { ($0 >= 0 && $0 < images.count) ? images[$0] : nil }
        let baseHex = img.flatMap { $0.base > 0 ? String(format: "0x%llx", $0.base) : nil }
        let addrHex = (img != nil && img!.base > 0 && imgOffset != nil) ? String(format: "0x%llx", img!.base &+ imgOffset!) : nil
        if let pImg = primaryImage, imgIdx == pImg.index, let addrHex, binaryAddresses.count < 12, seenAddrs.insert(addrHex).inserted {
            binaryAddresses.append(addrHex)
        }
        if frameIdx < 16 {
            parsedFrames.append([
                "frame_index": j(frameIdx), "image_index": jo(imgIdx), "image_name": jo(img.flatMap { $0.name.isEmpty ? nil : $0.name }),
                "image_offset": jo(imgOffset), "image_base_hex": jo(baseHex), "address_hex": jo(addrHex),
                "symbol": jo(frame.nonEmptyStr("symbol")), "symbol_location": jo(frame.int64("symbolLocation")),
                "source_file": jo(frame.nonEmptyStr("sourceFile")), "source_line": jo(frame.int("sourceLine")),
            ])
        }
    }
    let binaryName = primaryImage.flatMap { $0.name.isEmpty ? nil : $0.name } ?? (procName.isEmpty ? "IELTSWorkbench" : procName)
    let arch = primaryImage.flatMap { $0.arch.isEmpty ? nil : $0.arch }
        ?? cpuType.flatMap { let u = $0.uppercased(); return u.contains("ARM") ? "arm64" : (u.contains("X86") ? "x86_64" : nil) }
        ?? "arm64"
    let loadAddrHex = primaryImage.flatMap { $0.base > 0 ? String(format: "0x%llx", $0.base) : nil }
    let dsymInfo = resolveDsymDwarfPath(binaryName: binaryName, customDsym: customDsym)
    let atosCommand = "atos -arch \(arch) -o \(shellQuoteIfNeeded(dsymInfo.path)) -l \(loadAddrHex ?? "<loadAddr>") \(binaryAddresses.isEmpty ? "<addr>" : binaryAddresses.joined(separator: " "))"
    return [
        "file_name": j(fileName), "file_path": j(fileURL.path(percentEncoded: false)), "file_size_bytes": j(fileSize),
        "proc_name": j(procName), "capture_time": j(captureTime), "incident_id": jo(incidentId),
        "app_version": jo(header.nonEmptyStr("app_version")), "build_version": jo(header.nonEmptyStr("build_version")),
        "os_version": jo(header.nonEmptyStr("os_version")), "cpu_type": jo(cpuType), "pid": jo(payload.int("pid")),
        "bug_type": jo(payload.nonEmptyStr("bug_type") ?? header.nonEmptyStr("bug_type")),
        "exception": payload.raw["exception"].map(anyToJSONVal) ?? .null,
        "termination": payload.raw["termination"].map(anyToJSONVal) ?? .null,
        "binary_name": j(binaryName), "binary_arch": j(arch),
        "binary_uuid": jo(primaryImage.flatMap { $0.uuid.isEmpty ? nil : $0.uuid } ?? sliceUUID),
        "binary_load_address": jo(loadAddrHex), "binary_size": jo(primaryImage.flatMap { $0.size > 0 ? $0.size : nil }),
        "faulting_thread_index": jo(faultingIdx), "faulting_thread_queue": jo(faultingThread?.nonEmptyStr("queue")),
        "faulting_thread_frame_count": j(rawFrames.count), "faulting_thread_frames": j(parsedFrames),
        "binary_frame_addresses": j(binaryAddresses), "dsym_dwarf_path": j(dsymInfo.path),
        "dsym_exists": j(dsymInfo.exists), "atos_command": j(atosCommand), "parse_error": .null,
    ]
}

private func handleObsCrashReports(args: [String]) throws {
    let f = try CLIFlags.parse(args: args, subcommand: "obs-crash-reports", valueFlags: ["limit", "dir", "dsym"])
    let limit = min(200, try f.int("limit", min: 1) ?? 10)
    let customDir = expandOptionalPath(f.str("dir")), customDsym = expandOptionalPath(f.str("dsym"))
    let targetDir = customDir ?? ("~/Library/Logs/DiagnosticReports" as NSString).expandingTildeInPath
    let fm = FileManager.default
    var isDir: ObjCBool = false
    if !(fm.fileExists(atPath: targetDir, isDirectory: &isDir) && isDir.boolValue) {
        if customDir != nil { throw CLIError.invalidArgument("Crash reports directory not found: '\(targetDir)'") }
        try writeObj([
            "directory": j(targetDir), "directory_exists": j(false),
            "total_matching_files": j(0), "limit": j(limit), "count": j(0), "reports": j([JSONVal]()),
        ])
        return
    }
    let items = try fm.contentsOfDirectory(
        at: URL(filePath: targetDir, directoryHint: .isDirectory),
        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]
    )
    let matched: [(url: URL, modDate: Date, size: Int64)] = items.compactMap { url in
        let lower = url.lastPathComponent.lowercased()
        guard lower.hasSuffix(".ips"), lower.hasPrefix("ieltsworkbench") || lower.hasPrefix("ielts-cli") else { return nil }
        let rv: URLResourceValues?
        do {
            rv = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
        } catch {
            let safeFile = ObsSanitizer.sanitizeText(url.lastPathComponent, maxLength: 128)
            let safeErr = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.cli.warning("CLI obs-crash-reports failed reading file attributes for \(safeFile, privacy: .public): \(safeErr, privacy: .public)")
            rv = nil
        }
        guard rv?.isRegularFile != false else { return nil }
        return (url, rv?.contentModificationDate ?? .distantPast, Int64(rv?.fileSize ?? 0))
    }.sorted { $0.modDate != $1.modDate ? $0.modDate > $1.modDate : $0.url.lastPathComponent > $1.url.lastPathComponent }
    let reports = matched.prefix(limit).map { parseIPSCrashReport(fileURL: $0.url, fileSize: $0.size, customDsym: customDsym) }
    try writeObj([
        "directory": j(targetDir), "directory_exists": j(true),
        "total_matching_files": j(matched.count), "limit": j(limit), "count": j(reports.count), "reports": j(reports),
    ])
}

private func parseClipEditArgs(
    args: [String], subcommand: String, extraFlags: [String] = []
) throws -> (flags: CLIFlags, stdin: JSONInput?, id: Int64, priority: StudyClipPriority?) {
    let f = try CLIFlags.parse(
        args: args, subcommand: subcommand, valueFlags: Set(["db", "id", "priority"] + extraFlags), allowPositional: true
    )
    let flagId = try f.parsedIdOrPositional(subcommand: subcommand)
    let flagPrio = try f.parsedPriority()
    let useStdin = flagId == nil && flagPrio == nil && extraFlags.allSatisfy { f.str($0) == nil }
    let inp = useStdin ? try JSONInput.fromStdin() : nil
    guard let id = try (inp?.reqInt64("id") ?? flagId) else {
        throw CLIError.invalidArgument("\(subcommand) requires --id <id> (or positional id)")
    }
    return (f, inp, id, useStdin ? try inp?.priority("priority") : flagPrio)
}

private func runCLI() throws {
    cliContext.reset()
    let args = CommandLine.arguments
    guard args.count >= 2 else { throw CLIError.missingSubcommand }
    let subcommand = args[1]
    cliContext.subcommand = subcommand

    func parseFlags(_ values: Set<String> = [], bools: Set<String> = [], positional: Bool = false) throws -> CLIFlags {
        try CLIFlags.parse(args: args, subcommand: subcommand, valueFlags: values, boolFlags: bools, allowPositional: positional)
    }
    func parseClipQuery(
        _ values: [String], bools: [String] = [], optionalStdin: Bool = false
    ) throws -> (f: CLIFlags, hasFlags: Bool, inp: JSONInput?, nav: ClipNavigationFilter) {
        let hasFlags = args.count > 2
        let f = hasFlags
            ? try parseFlags(Set(["db", "skill", "source-test"] + values), bools: Set(["unclassified"] + bools))
            : CLIFlags()
        let inp = !hasFlags ? (optionalStdin ? (isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil) : try JSONInput.fromStdin()) : nil
        let skill = try parseOptionalSkill(f.str("skill") ?? inp?.str("skill"))
        let src = f.str("source-test") ?? inp?.str("source_test")
        let unclass = f.flag("unclassified") || (inp?.bool("unclassified") == true)
        let nav: ClipNavigationFilter = skill.map { s in
            if unclass { return .unclassified(skill: s) }
            if let t = src.map(trim), !t.isEmpty { return .source(skill: s, sourceTest: t) }
            return .skill(s)
        } ?? .all
        return (f, hasFlags, inp, nav)
    }

    func resolveObsSince(_ raw: String?, sessionID: String? = nil) -> String? {
        if let raw = raw.map(trim), !raw.isEmpty {
            return raw.lowercased() == "all" ? nil : raw
        }
        if let sid = sessionID.map(trim), !sid.isEmpty { return nil }
        return DatabaseManager.recentWindowSinceISO()
    }

    switch subcommand {
    case "help", "--help", "-h":
        try handleHelp(args: args, subcommand: subcommand)

    case "band":
        let inp = try JSONInput.fromStdin()
        let score = try BandCalculator.bandScore(skillName: try inp.reqStr("skill"), rawScore: try inp.reqInt("raw_score"))
        try writeObj(["band_score": j(score)])

    case "overall":
        try writeObj(["overall": j(try BandCalculator.overallBand(scores: try JSONInput.fromStdin().reqDoubles("scores")))])

    case "skill-band":
        try writeObj(["band_score": j(try BandCalculator.skillBand(scores: try JSONInput.fromStdin().reqDoubles("scores")))])

    case "dashboard-overall":
        let inp = try JSONInput.fromStdin()
        let hasRecords = inp.raw.keys.contains("records") && !(inp.raw["records"] is NSNull)
        let hasSkills = inp.raw.keys.contains("skills") && !(inp.raw["skills"] is NSNull)
        if hasRecords && hasSkills {
            throw CLIError.invalidArgument("Provide either 'records' or 'skills' for dashboard-overall, not both.")
        }
        if hasRecords {
            guard let rawRecords = inp.raw["records"] as? [Any] else {
                throw CLIError.invalidArgument("Field 'records' must be a JSON array.")
            }
            var records: [OfficialBandRecord] = []
            records.reserveCapacity(rawRecords.count)
            for (idx, elem) in rawRecords.enumerated() {
                guard let dict = elem as? [String: Any] else {
                    throw CLIError.invalidArgument("records[\(idx)] must be a JSON object.")
                }
                let item = JSONInput(raw: dict)
                let skill = try parseSkill(try item.reqStr("skill"))
                let band = try item.reqDbl("band_score")
                let practicedDate = item.str("practiced_date") ?? ""
                let canonicalTestKey = item.str("canonical_test_key") ?? ""
                let logId = try parseOptionalJSONInt64(item, key: "log_id") ?? Int64(idx + 1)
                let testName = item.str("test_name") ?? ""
                let isAssembled = item.bool("is_assembled") ?? false
                records.append(OfficialBandRecord(
                    logId: logId,
                    practicedDate: practicedDate,
                    skill: skill,
                    bandScore: band,
                    testName: testName,
                    isAssembled: isAssembled,
                    canonicalTestKey: canonicalTestKey
                ))
            }
            try writeJSON(try BandCalculator.dashboardOverall(records: records))
        } else if hasSkills {
            guard let sk = inp.dict("skills") else {
                throw CLIError.invalidArgument("Missing or invalid field 'skills'")
            }
            func reqSkillDoubles(_ key: String) throws -> [Double] {
                guard let val = sk.raw[key], !(val is NSNull) else { return [] }
                guard let arr = sk.doubles(key) else {
                    throw CLIError.invalidArgument("Field 'skills.\(key)' must be an array of numbers.")
                }
                return arr
            }
            try writeJSON(try BandCalculator.dashboardOverall(
                listening: try reqSkillDoubles("listening"),
                reading: try reqSkillDoubles("reading"),
                writing: try reqSkillDoubles("writing"),
                speaking: try reqSkillDoubles("speaking")
            ))
        } else {
            throw CLIError.invalidArgument("Missing required field 'records' (or unkeyed 'skills').")
        }

    case "classify-listening":
        try writeJSON(ErrorClassifier.classifyListening(try cliJSONDecoder.decode([ListeningClassificationInput].self, from: try readStdinData())))

    case "parse-capture":
        try writeJSON(try KoolearnCaptureParser.parse(payloadData: try readStdinData()))

    case "clip-upsert":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        try writeJSON(try f.openDB(fallbackPath: inp.str("db")).upsertStudyClip(
            selectedText: try inp.reqStr("selected_text"), contextSentence: try inp.reqStr("context_sentence"),
            highlightStart: inp.int("highlight_start") ?? 0, highlightEnd: inp.int("highlight_end") ?? 0,
            note: inp.str("note") ?? "", meaning: inp.str("meaning") ?? "", priority: try inp.priority("priority"),
            skill: try inp.str("skill").map(parseSkill) ?? .reading,
            sourceTest: inp.str("source_test") ?? "", sourceURL: inp.str("source_url") ?? ""
        ))

    case "clip-list":
        let q = try parseClipQuery(["mastered", "priority", "sort"])
        let prio: ClipPriorityFilter = (q.hasFlags
            ? (try q.f.str("priority").map { try parseEnum($0, ClipPriorityFilter.parse, label: "priority") })
            : (try q.inp?.priorityFilter("priority"))) ?? .all
        let mastered: ClipMasteredFilter = try (q.f.str("mastered") ?? q.inp?.str("mastered")).map {
            try parseEnum(trim($0).lowercased(), ClipMasteredFilter.init(rawValue:), label: "mastered filter")
        } ?? .all
        let sort: ClipSortOrder = try (q.f.str("sort") ?? q.inp?.str("sort")).map(trim).flatMap { $0.isEmpty ? nil : $0 }.map {
            try parseEnum($0, ClipSortOrder.parse, label: "sort order")
        } ?? .recentFirst
        let db = try q.f.openDB(readOnly: true, fallbackPath: q.inp?.str("db"))
        let result = try db.fetchStudyClips(mastered: mastered, filter: q.nav, priorityFilter: prio, sortOrder: sort)
        try writeClipListResultJSON(result)

    case "clip-toggle-mastered":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        try writeClip(try f.openDB(fallbackPath: inp.str("db")).toggleStudyClipMastered(id: try inp.reqInt64("id"), isMastered: try inp.reqBool("is_mastered")))

    case "clip-update-note":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        try writeClip(try f.openDB(fallbackPath: inp.str("db")).updateStudyClipNote(id: try inp.reqInt64("id"), note: try inp.reqStr("note")))

    case "clip-update-meaning":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        try writeClip(try f.openDB(fallbackPath: inp.str("db")).updateStudyClipMeaning(id: try inp.reqInt64("id"), meaning: try inp.reqStr("meaning")))

    case "clip-update-priority":
        let ctx = try parseClipEditArgs(args: args, subcommand: "clip-update-priority")
        guard let prio = ctx.priority else {
            let msg = ctx.stdin != nil
                ? "Missing required field 'priority'"
                : "clip-update-priority requires --priority <0|1|2|3|unrated|low|medium|high>"
            throw CLIError.invalidArgument(msg)
        }
        try writeClip(try ctx.flags.openDB(fallbackPath: ctx.stdin?.str("db")).updateStudyClipPriority(id: ctx.id, priority: prio))

    case "clip-update":
        let ctx = try parseClipEditArgs(args: args, subcommand: "clip-update", extraFlags: ["note", "meaning"])
        let note = ctx.stdin != nil ? ctx.stdin?.str("note") : ctx.flags.str("note")
        let meaning = ctx.stdin != nil ? ctx.stdin?.str("meaning") : ctx.flags.str("meaning")
        guard note != nil || meaning != nil || ctx.priority != nil else {
            let msg = ctx.stdin != nil
                ? "clip-update payload requires at least one of note, meaning, or priority"
                : "clip-update requires at least one of --note, --meaning, or --priority"
            throw CLIError.invalidArgument(msg)
        }
        try writeClip(try ctx.flags.openDB(fallbackPath: ctx.stdin?.str("db")).updateStudyClip(
            id: ctx.id, note: note, meaning: meaning, priority: ctx.priority
        ))

    case "clip-record-recall":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        let outcome = try f.openDB(fallbackPath: inp.str("db")).recordStudyClipRecall(
            id: try inp.reqInt64("id"), passed: try inp.reqBool("passed"),
            hadMissedEarlierInSprint: inp.bool("had_missed_earlier") ?? false,
            isEarlyCooldownPractice: inp.bool("is_early_cooldown") ?? false,
            now: try parseOptionalNow(inp.str("now"))
        )
        try writeObj(["clip": j(outcome.clip), "transition": j(outcome.transition)])

    case "clip-sprint-queue":
        let q = try parseClipQuery(["max-count", "now"], bools: ["include-early-cooldown"], optionalStdin: true)
        let clips = try q.f.openDB(readOnly: true, fallbackPath: q.inp?.str("db")).fetchClipsForConsolidation(filter: q.nav)
        let maxCount = (try q.f.int("max-count") ?? q.inp?.int("max_count")) ?? StudyClipConsolidationEngine.defaultSprintMaxCount
        try writeJSON(StudyClipConsolidationEngine.buildSprintQueue(
            clips: clips, maxCount: maxCount,
            now: try parseOptionalNow(q.f.str("now") ?? q.inp?.str("now")),
            includeEarlyCooldown: q.f.flag("include-early-cooldown") || (q.inp?.bool("include_early_cooldown") == true)
        ))

    case "clip-mask-spoiler":
        let inp = try JSONInput.fromStdin()
        try writeObj(["masked": j(StudyClipConsolidationEngine.maskSpoiler(in: try inp.reqStr("text"), target: try inp.reqStr("target")))])

    case "clip-eval-answer":
        let inp = try JSONInput.fromStdin()
        try writeJSON(StudyClipConsolidationEngine.evaluateTypedAnswer(input: try inp.reqStr("input"), expected: try inp.reqStr("expected")))

    case "clip-resolve-mode":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        let id = try inp.reqInt64("id")
        guard let clip = try f.openDB(readOnly: true, fallbackPath: inp.str("db")).fetchStudyClip(id: id) else {
            throw CLIError.invalidArgument("Study clip \(id) not found")
        }
        let mode = StudyClipConsolidationEngine.resolveMode(for: clip)
        let meta = StudyClipConsolidationEngine.prepareMetadata(for: clip)
        try writeObj([
            "mode": j(mode.rawValue), "requires_typing": j(mode.requiresTyping),
            "surrounding_word_count": j(meta.surroundingWordCount), "has_usable_cloze_context": j(meta.hasUsableClozeContext),
            "is_full_sentence": j(meta.isFullSentence), "has_distinct_context_sentence": j(meta.hasDistinctContextSentence),
            "cloze": j(meta.cloze),
        ])

    case "clip-delete":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        try writeObj(["deleted": j(try f.openDB(fallbackPath: inp.str("db")).deleteStudyClip(id: try inp.reqInt64("id")))])

    case "clip-delete-matching":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        let db = try f.openDB(fallbackPath: inp.str("db"))
        let scopeRaw = (inp.str("scope") ?? "exact").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scope: StudyClipMatchScope
        switch scopeRaw {
        case "exact":
            scope = .exactContext
        case "source":
            guard let skill = Skill(rawValue: (inp.str("skill") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                throw CLIError.invalidArgument("Invalid or missing skill for source scope")
            }
            scope = .source(skill: skill, sourceTest: inp.str("source_test") ?? "")
        case "writing_submission":
            let subId = try inp.reqInt64("writing_submission_id")
            guard let submission = try db.fetchWritingSubmission(id: subId) else {
                throw CLIError.invalidArgument("Writing submission \(subId) not found")
            }
            scope = .writingSubmission(submission)
        default:
            throw CLIError.invalidArgument("Unsupported scope: \(scopeRaw)")
        }
        let deletedIds = try db.deleteStudyClip(
            selectedText: try inp.reqStr("selected_text"),
            contextSentence: inp.str("context_sentence") ?? "",
            highlightStart: inp.int("highlight_start") ?? 0,
            highlightEnd: inp.int("highlight_end") ?? 0,
            scope: scope
        )
        try writeObj(["deleted": j(!deletedIds.isEmpty), "deleted_ids": j(deletedIds)])

    case "clip-resolve-display":
        let inp = try JSONInput.fromStdin()
        try writeJSON(StudyClip.resolveDisplaySelection(
            selectedText: try inp.reqStr("selected_text"), contextSentence: try inp.reqStr("context_sentence"),
            start: inp.int("highlight_start") ?? 0, end: inp.int("highlight_end") ?? 0
        ))

    case "phonetic-parse":
        let inp = try JSONInput.fromStdin()
        let accent = inp.str("accent").flatMap(ClipSpeechAccent.init(rawValue:)) ?? .british
        try writeObj(["parsed": jo(PhoneticFormatter.extractStandardIPA(
            fromDefinition: try inp.reqStr("definition"), queriedTerm: try inp.reqStr("queried_term"), preferredAccent: accent
        ))])

    case "dictionary-parse":
        let inp = try JSONInput.fromStdin()
        let term = try inp.reqStr("queried_term")
        let accent = inp.str("accent").flatMap(ClipSpeechAccent.init(rawValue:)) ?? .british
        let normalized = LocalDictionaryFormatter.normalizeQuery(term)
        let entry = LocalDictionaryFormatter.parse(definition: try inp.reqStr("definition"), queriedTerm: term, preferredAccent: accent)
        try writeObj([
            "entry": jo(entry), "normalized_query": j(normalized),
            "fallback_candidates": j(LocalDictionaryFormatter.fallbackQueryCandidates(for: normalized)),
            "dictionary_url": jo(LocalDictionaryFormatter.dictionaryAppURL(for: term)?.absoluteString),
            "menu_title_term": jo(inp.str("menu_title").flatMap(LocalDictionaryFormatter.extractTermFromLookupMenuTitle)),
        ])

    case "dashboard-diagnostics":
        let f = try parseFlags(["db"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let db = try f.openDB(readOnly: true, fallbackPath: inp?.str("db"))
        try writeJSON(diagnosticsJSON(try db.fetchDashboardDiagnostics()))

    case "dashboard-snapshot":
        let f = try parseFlags(["db", "now"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let rawNow = f.str("now") ?? inp?.str("now")
        let nowDate: Date
        if let rawNow, !trim(rawNow).isEmpty {
            guard let parsed = StudyClipConsolidationEngine.parseLocalTimestamp(rawNow) else {
                throw CLIError.invalidArgument("Invalid 'now' timestamp: \(rawNow)")
            }
            nowDate = parsed
        } else {
            nowDate = Date()
        }
        let snap = try f.openDB(readOnly: true, fallbackPath: inp?.str("db"))
            .fetchDashboardSnapshot(now: nowDate)
        try writeObj([
            "overall": jo(snap.overallResult.overall), "skills": j(snap.overallResult.skills),
            "trend_points": j(snap.trendPoints.map {
                ["log_id": j($0.logId), "practiced_date": j($0.practicedDate), "skill": j($0.skill.rawValue),
                 "band_score": j($0.bandScore), "test_name": j($0.testName)] as JSONVal
            }),
            "y_axis": j(BandCalculator.trendYAxisScale(for: snap.trendPoints.map(\.bandScore))),
            "diagnostics": diagnosticsJSON(snap.diagnostics),
            "closed_loop": j(snap.closedLoop),
        ])

    case "trend-y-axis":
        try writeJSON(BandCalculator.trendYAxisScale(for: try JSONInput.fromStdin().reqDoubles("scores")))

    case "practice-logs":
        let f = try parseFlags(["db", "skill"], bools: ["include-archived"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let skillFilter = try parseOptionalSkill(f.str("skill") ?? inp?.str("skill"))
        let includeArchived = f.flag("include-archived") || (inp?.bool("include_archived") == true)
        let db = try f.openDB(readOnly: true, fallbackPath: inp?.str("db"))
        try writeObj(["logs": j(try db.fetchPracticeLogs(skill: skillFilter, includeArchived: includeArchived).map {
            ["id": j($0.id), "practiced_date": j($0.practicedDate), "skill": j($0.skill.rawValue), "test_name": j($0.testName),
             "raw_score": jo($0.rawScore), "total_questions": j($0.totalQuestions), "band_score": jo($0.bandScore),
             "official_band_score": jo($0.officialBandScore), "is_single_section": j($0.isSingleSectionDrill),
             "raw_score_summary": jo($0.rawScoreSummary),
             "canonical_test_key": j($0.canonicalTestKey), "canonical_unit_key": j($0.canonicalUnitKey),
             "source_entity_id": j($0.sourceEntityId), "attempt_status": j($0.attemptStatus.rawValue)] as JSONVal
        })])

    case "capture-fingerprint-exists":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        let db = try f.openDB(readOnly: true, fallbackPath: inp.str("db"))
        try writeObj(["exists": j(try db.captureFingerprintExists(try inp.reqStr("fingerprint")))])

    case "capture-richness":
        let f = try parseFlags(["db"])
        let inp = try JSONInput.fromStdin()
        let includeCanonical = inp.bool("include_canonical") == true
        let db = try f.openDB(readOnly: true, fallbackPath: inp.str("db"))
        let r = try db.fetchPersistedCaptureRichness(forFingerprint: try inp.reqStr("fingerprint"))
        try writeObj(["richness": r.map { item -> JSONVal in
            var obj: [String: JSONVal] = [
                "tier": j(item.tier), "detail_score": j(item.detailScore),
                "essay_normalized_text": jo(item.essayNormalizedText), "has_uncached_media": j(item.hasUncachedMedia),
            ]
            if includeCanonical {
                obj["attempt_status"] = j(item.attemptStatus.rawValue)
                obj["is_archived_match"] = j(item.isArchivedMatch)
                obj["canonical_test_key"] = j(item.canonicalTestKey)
                obj["canonical_unit_key"] = j(item.canonicalUnitKey)
                obj["dedup_match_kind"] = j(item.dedupMatchKind.rawValue)
            }
            return .object(obj)
        } ?? .null])

    case "save-capture":
        let f = try parseFlags(["db"], bools: ["allow-clear-guessed"])
        let draft = try KoolearnCaptureParser.parse(payloadData: try readStdinData())
        let savedId = try f.openDB().saveCaptureDraft(draft, allowClearGuessed: f.flag("allow-clear-guessed"))
        let mode: String = switch draft {
        case .objectiveTest: "objective"
        case .writing: "writing"
        case .speaking: "speaking"
        case .snapshot: "snapshot"
        }
        try writeObj(["id": j(savedId), "mode": j(mode)])

    case "resolve-objective-result-url":
        let inp = try JSONInput.fromStdin()
        let siblings: [(String, String)] = inp.dicts("sibling_clip_entries").compactMap {
            guard let t = $0.str("source_test"), let u = $0.str("source_url") else { return nil }
            return (t, u)
        }
        try writeObj(["url": jo(KoolearnCaptureParser.resolveObjectiveResultURL(
            skill: try parseSkill(try inp.reqStr("skill")),
            testName: inp.str("test_name") ?? "",
            sourceUrl: inp.str("source_url") ?? "", captureFingerprint: inp.str("capture_fingerprint") ?? "",
            relatedClipSourceUrl: inp.str("related_clip_source_url"), siblingClipEntries: siblings
        ))])

    case "backfill-candidates":
        let f = try parseFlags(["db", "skill"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let skillFilter = try parseOptionalSkill(f.str("skill") ?? inp?.str("skill"))
        let db = try f.openDB(readOnly: true, fallbackPath: inp?.str("db"))
        var clipCache: [Skill: (siblings: [(sourceTest: String, sourceUrl: String)], related: [String: String])] = [:]
        let candidates: [JSONVal] = try db.fetchLogsNeedingMaterialBackfill(skill: skillFilter).map { log in
            let entry = clipCache[log.skill] ?? {
                let loaded: [(sourceTest: String, sourceUrl: String)]
                do {
                    loaded = try db.findRelatedStudyClipSourceUrls(skill: log.skill.rawValue)
                } catch {
                    let safeErr = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                    ObsLog.cli.warning("CLI backfill-candidates failed loading related study clips for skill=\(log.skill.rawValue, privacy: .public): \(safeErr, privacy: .public)")
                    loaded = []
                }
                let rel = Dictionary(loaded.compactMap { e -> (String, String)? in
                    let k = trim(e.sourceTest).lowercased()
                    return k.isEmpty ? nil : (k, e.sourceUrl)
                }, uniquingKeysWith: { first, _ in first })
                clipCache[log.skill] = (loaded, rel)
                return (loaded, rel)
            }()
            let normTest = trim(log.testName).lowercased()
            let resolved = KoolearnCaptureParser.resolveObjectiveResultURL(
                skill: log.skill, testName: log.testName, sourceUrl: log.sourceUrl, captureFingerprint: log.captureFingerprint,
                relatedClipSourceUrl: normTest.isEmpty ? nil : entry.related[normTest], siblingClipEntries: entry.siblings
            )
            return [
                "id": j(log.id), "skill": j(log.skill.rawValue), "test_name": j(log.testName),
                "capture_fingerprint": j(log.captureFingerprint), "source_url": j(log.sourceUrl), "resolved_url": jo(resolved),
            ]
        }
        try writeObj(["count": j(candidates.count), "logs": j(candidates)])

    case "media-url-allowed":
        let ok = URL(string: try JSONInput.fromStdin().reqStr("url")).map(KoolearnMediaDownloader.isAllowedMediaURL) ?? false
        try writeObj(["allowed": j(ok)])

    case "validate-media-bytes":
        let inp = try JSONInput.fromStdin()
        let kind = try parseEnum(trim(try inp.reqStr("kind")).lowercased(), AttachmentKind.init(rawValue:), label: "attachment kind")
        guard let bytes = Data(base64Encoded: try inp.reqStr("base64")) else { throw CLIError.invalidArgument("Invalid base64 payload") }
        let ext = KoolearnMediaDownloader.detectValidatedExtension(
            data: bytes, kind: kind, contentType: inp.str("content_type"), url: inp.str("url").flatMap(URL.init(string:))
        )
        try writeObj(["valid": j(ext != nil), "extension": jo(ext)])

    case "attachment-prune":
        let f = try parseFlags(["db"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let minAge = inp?.dbl("minimum_age_seconds") ?? 60.0
        try writeObj(["deleted": j(try f.openDB(fallbackPath: inp?.str("db")).pruneOrphanAttachments(minimumAgeSeconds: minAge))])

    case "attachment-index":
        let inp = try JSONInput.fromStdin(), action = try inp.reqStr("action"), store = AttachmentStore()
        var relPath: String? = nil, protected: [String]? = nil
        func reqKind(_ ctx: String) throws -> AttachmentKind {
            guard let ks = inp.str("kind"), let k = AttachmentKind(rawValue: trim(ks).lowercased()) else {
                throw CLIError.invalidArgument(ctx)
            }
            return k
        }
        switch action.lowercased() {
        case "save":
            let kind = try reqKind("attachment-index save requires kind and base64.")
            guard let b64 = inp.str("base64"), let data = Data(base64Encoded: b64) else {
                throw CLIError.invalidArgument("attachment-index save requires kind and base64.")
            }
            let rel = try store.saveAttachment(data: data, kind: kind, preferredExtension: inp.str("extension"))
            if let remote = inp.str("remote_url"), !trim(remote).isEmpty { try store.recordCachedMedia(remoteURL: remote, relativePath: rel) }
            relPath = rel
        case "save-file":
            let kind = try reqKind("attachment-index save-file requires kind and source_path.")
            guard let rawSrc = inp.str("source_path").map(trim), !rawSrc.isEmpty else {
                throw CLIError.invalidArgument("attachment-index save-file requires kind and source_path.")
            }
            let srcURL = try resolveExistingFileURL(rawSrc, notFoundPrefix: "Source file")
            let prefExt = inp.str("extension") ?? (srcURL.pathExtension.isEmpty ? nil : srcURL.pathExtension)
            relPath = try saveFileToStore(srcURL, kind: kind, preferredExtension: prefExt, remoteURL: inp.str("remote_url"), store: store)
        case "record":
            guard let remote = inp.str("remote_url"), let rel = inp.str("relative_path") else {
                throw CLIError.invalidArgument("attachment-index record requires remote_url and relative_path.")
            }
            try store.recordCachedMedia(remoteURL: remote, relativePath: rel)
            relPath = store.cachedRelativePath(forRemoteURL: remote)
        case "lookup":
            guard let remote = inp.str("remote_url") else { throw CLIError.invalidArgument("attachment-index lookup requires remote_url.") }
            relPath = store.cachedRelativePath(forRemoteURL: remote)
        case "protected":
            protected = Array(store.protectedRelativePaths()).sorted()
        default:
            throw CLIError.invalidArgument("Unsupported attachment-index action '\(action)'")
        }
        try writeObj(["relative_path": jo(relPath), "protected_paths": jo(protected)])

    case "db-stats":
        let f = try parseFlags(["db", "skill", "error-code", "preferred-log-id"], bools: ["only-wrong"])
        let inp = isatty(STDIN_FILENO) == 0 ? try JSONInput.fromOptionalStdin() : nil
        let db = try f.openDB(readOnly: true, fallbackPath: inp?.str("db"))
        let skill = try parseOptionalSkill(f.str("skill") ?? inp?.str("skill"))
        let onlyWrong = f.flag("only-wrong") || (inp?.bool("only_wrong") ?? false)
        let errorCode = f.str("error-code") ?? inp?.str("error_code")
        let preferredLogId = try f.int64("preferred-log-id") ?? inp?.int64("preferred_log_id")
        let firstMatch = try skill.flatMap {
            try db.fetchFirstLogIdMatching(
                skill: $0, onlyWrong: onlyWrong, errorCode: errorCode, preferredLogId: preferredLogId
            )
        }
        try writeObj([
            "backfill_count": j(try db.countLogsNeedingMaterialBackfill(skill: skill)),
            "clip_consolidation_count": j(try db.countClipsForConsolidation(filter: skill.map { .skill($0) } ?? .all)),
            "first_matching_log_id": jo(firstMatch),
        ])

    case "db-health":
        try handleDbHealth(args: args)

    case "db-backup":
        try handleDbBackup(args: args)

    case "db-verify-backup":
        try handleDbVerifyBackup(args: args)

    case "agy-lint":
        try handleAgyLint(args: args)

    case "answers-match":
        let inp = try JSONInput.fromStdin()
        let ua = try inp.reqStr("user_answer"), ca = try inp.reqStr("correct_answer")
        try writeObj([
            "matched": j(ErrorClassifier.answersMatch(userAnswer: ua, correctAnswer: ca)),
            "variants": j(ErrorClassifier.normalizedAnswerVariants(from: ca)),
        ])

    case "writing-review-inspect":
        let f = try parseFlags(["db", "id"], bools: ["include-archived"]), db = try f.openDB(readOnly: true)
        if let id = try f.int64("id") {
            guard let sub = try db.fetchWritingSubmission(id: id) else { throw CLIError.invalidArgument("Writing submission \(id) not found") }
            try writeJSON(writingInspectInfo(sub).json)
        } else {
            let items = try db.fetchWritingSubmissions(includeArchived: f.flag("include-archived")).map { writingInspectInfo($0).json }
            try writeObj(["count": j(items.count), "items": j(items)])
        }

    case "writing-review-update":
        try handleWritingReviewUpdate(args: args)

    case "review-drills-sync":
        try handleReviewDrillsSync(args: args)

    case "review-drills-inspect":
        try handleReviewDrillsInspect(args: args)

    case "review-drills-grade":
        try handleReviewDrillsGrade(args: args)

    case "speaking-review-inspect":
        let f = try parseFlags(["db", "id"], bools: ["pending", "include-archived"]), db = try f.openDB(readOnly: true)
        if let id = try f.int64("id") {
            guard let b = try db.fetchSpeakingSessionBundle(id: id) else { throw CLIError.invalidArgument("Speaking session \(id) not found") }
            try writeJSON(speakingInspectInfo(session: b.session, turns: b.turns, store: db.attachmentStore).json)
        } else {
            let pendingOnly = f.flag("pending")
            let sessions = try db.fetchSpeakingSessions(includeArchived: f.flag("include-archived"))
            let turnsBySession = try db.fetchSpeakingTurns(sessionIds: sessions.map(\.id))
            let items: [JSONVal] = sessions.compactMap { s in
                let turns = turnsBySession[s.id] ?? []
                if pendingOnly && !(s.status == .recorded || turns.contains(where: \.needsAgyReview)) { return nil }
                return speakingInspectInfo(session: s, turns: turns, store: db.attachmentStore).json
            }
            try writeObj(["count": j(items.count), "items": j(items)])
        }

    case "speaking-review-update":
        try handleSpeakingReviewUpdate(args: args)

    case "speaking-import":
        let f = try parseFlags(["db", "input-file"]), data = try readInputData(file: f.str("input-file"))
        var draft = try cliJSONDecoder.decode(CapturedSpeakingDraft.self, from: data)
        let rawQuestions = try JSONInput.parse(data).dicts("questions")
        let preparedAudioSlots = try AudioIngestor.prepareSlots(rawQuestions: rawQuestions, questions: draft.questions)
        let db = try f.openDB()
        var audio = AudioIngestor(store: db.attachmentStore)
        try audio.ingestBatch(preparedAudioSlots, into: &draft.questions)
        let sid = try db.saveSpeakingCapture(draft)
        let turns = try db.fetchSpeakingTurns(sessionId: sid)
        try writeObj([
            "id": j(sid), "mode": j("speaking"), "turn_count": j(turns.count),
            "recorded_turn_count": j(turns.filter(\.hasUserAudio).count), "ingested_audio_paths": j(audio.ingested),
        ])

    case "review-switcher-inspect":
        let f = try parseFlags(["db", "segment", "selected-id"])
        let seg = trim(f.str("segment") ?? "reading").lowercased()
        let selId = try f.int64("selected-id")
        let db = try f.openDB(readOnly: true)
        var obj: [String: JSONVal] = ["segment": j(seg)]
        func pick<T>(_ list: [T], idOf: (T) -> Int64, title: (T) -> String) -> T? {
            let chosen = selId.flatMap { id in list.first { idOf($0) == id } } ?? list.first
            if let c = chosen { obj["selected_id"] = j(idOf(c)) }
            obj["trigger_title"] = j(chosen.map(title) ?? "暂无记录")
            return chosen
        }
        switch seg {
        case "listening", "reading":
            let skill: Skill = (seg == "listening") ? .listening : .reading
            let logs = try db.fetchPracticeLogs(skill: skill)
            let chosen = pick(logs, idOf: \.id, title: ReviewRecordHierarchy.objectiveDisplayTitle(for:))
            obj["nodes"] = j(ReviewRecordHierarchy.buildObjectiveMenu(logs: logs, skill: skill, selectedId: chosen?.id))
        case "writing":
            let subs = try db.fetchWritingSubmissions()
            let chosen = pick(subs, idOf: \.id, title: ReviewRecordHierarchy.writingDisplayTitle(for:))
            if let c = chosen {
                obj["writing_clip_source_test"] = j(ReviewRecordHierarchy.writingClipSourceTest(for: c))
                obj["writing_clipped_texts"] = j(try db.fetchWritingClippedTexts(for: c))
            }
            obj["nodes"] = j(ReviewRecordHierarchy.buildWritingMenu(submissions: subs, selectedId: chosen?.id))
        case "speaking":
            let sessions = try db.fetchSpeakingSessions()
            let chosen = pick(sessions, idOf: \.id, title: ReviewRecordHierarchy.speakingDisplayTitle(for:))
            if let c = chosen { obj["speaking_clip_source_test"] = j(ReviewRecordHierarchy.speakingClipSourceTest(for: c)) }
            obj["nodes"] = j(ReviewRecordHierarchy.buildSpeakingMenu(sessions: sessions, selectedId: chosen?.id))
        default:
            throw CLIError.invalidArgument("Unknown segment for review-switcher-inspect: '\(seg)'")
        }
        try writeObj(obj)

    case "obs-audit":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union(["limit"]))
        let sinceArg = f.str("since").map(trim).flatMap { $0.lowercased() == "all" ? nil : ($0.isEmpty ? nil : $0) }
        try writeJSON(try f.openDB(readOnly: true).fetchCaptureAuditReport(
            limit: try f.int("limit", min: 1) ?? 100, sinceTS: sinceArg, untilTS: f.str("until"), sessionID: f.str("session-id")
        ))

    case "obs-summary":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union(["top"]))
        let sid = f.str("session-id")
        try writeJSON(try f.openDB(readOnly: true).fetchObservabilitySummary(
            sinceTS: resolveObsSince(f.str("since"), sessionID: sid), untilTS: f.str("until"),
            sessionID: sid, topLimit: try f.int("top", min: 1) ?? 10
        ))

    case "obs-perf":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union(["kind", "metric"]), bools: ["live-sample"])
        let kind = try f.enumFlag("kind", as: ObsPerfSampleKind.self)
        let live = f.flag("live-sample") ? RuntimePerfSampler.shared.sample(checkpoint: "cli_live_sample") : nil
        let sid = f.str("session-id")
        let report = try f.openDB(readOnly: true).fetchPerfReport(
            sinceTS: resolveObsSince(f.str("since"), sessionID: sid), untilTS: f.str("until"), sessionID: sid,
            sampleKind: kind, metricName: f.str("metric"), liveSample: live
        )
        try writeObj(["total_samples": j(report.total_samples), "by_category": j(report.by_category), "live_sample": report.live_sample.map(liveSampleJSON) ?? .null])

    case "obs-slo":
        let f = try parseFlags(CLIFlags.obsWindowFlags)
        let sid = f.str("session-id")
        try writeJSON(try f.openDB(readOnly: true).fetchSLOReport(
            sinceTS: resolveObsSince(f.str("since"), sessionID: sid), untilTS: f.str("until"), sessionID: sid
        ))

    case "obs-trace":
        let f = try parseFlags(["db", "trace-id", "limit"], positional: true)
        guard let traceID = (f.str("trace-id") ?? f.positionals.first).map(trim), !traceID.isEmpty else {
            throw CLIError.invalidArgument("obs-trace requires --trace-id <id>")
        }
        try writeJSON(try f.openDB(readOnly: true).fetchTraceTimeline(traceID: traceID, limit: try f.int("limit", min: 1) ?? 200))

    case "obs-raw-capture":
        let f = try parseFlags(["db", "id"], positional: true)
        guard let id = try f.parsedIdOrPositional(subcommand: "obs-raw-capture") else {
            throw CLIError.invalidArgument("obs-raw-capture requires --id <id>")
        }
        guard let detail = try f.openDB(readOnly: true).fetchRawCapture(id: id) else {
            throw CLIError.invalidArgument("Raw capture \(id) not found")
        }
        try writeJSON(detail)

    case "obs-events":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union(["event-type", "trace-id", "source", "surface", "control-id", "limit"]))
        let limit = try f.int("limit", min: 1) ?? 200
        let events = try f.openDB(readOnly: true).fetchObservabilityEvents(
            since: f.str("since"), until: f.str("until"), sessionID: f.str("session-id"),
            eventType: f.str("event-type"), traceID: f.str("trace-id"),
            source: f.str("source"), surface: f.str("surface"), controlID: f.str("control-id"), limit: limit
        )
        try writeObj(["count": j(events.count), "limit": j(limit), "events": j(events)])

    case "obs-inputs":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union([
            "source", "surface", "field-name", "action", "entity-type", "entity-id", "limit",
        ]))
        let limit = try f.int("limit", min: 1) ?? 200
        let inputs = try f.openDB(readOnly: true).fetchObservabilityInputEvents(
            since: f.str("since"), until: f.str("until"), sessionID: f.str("session-id"),
            source: f.str("source"), surface: f.str("surface"), fieldName: f.str("field-name"),
            action: f.str("action"), entityType: f.str("entity-type"), entityID: f.str("entity-id"), limit: limit
        )
        try writeObj(["count": j(inputs.count), "limit": j(limit), "inputs": j(inputs)])

    case "obs-audio-events":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union([
            "play-session-id", "skill", "bar-surface", "entity-type", "entity-id",
            "speaking-turn-id", "review-drill-id", "action", "limit",
        ]))
        let limit = try f.int("limit", min: 1) ?? 200
        let events = try f.openDB(readOnly: true).fetchObservabilityAudioEvents(
            since: f.str("since"), until: f.str("until"), sessionID: f.str("session-id"),
            playSessionID: f.str("play-session-id"), skill: f.str("skill"), barSurface: f.str("bar-surface"),
            entityType: f.str("entity-type"), entityID: try f.int64("entity-id"),
            speakingTurnID: try f.int64("speaking-turn-id"), reviewDrillID: try f.int64("review-drill-id"),
            action: f.str("action"), limit: limit
        )
        try writeObj(["count": j(events.count), "limit": j(limit), "audio_events": j(events)])

    case "speaking-takes":
        let f = try parseFlags([
            "db", "speaking-session-id", "speaking-turn-id", "review-drill-id", "source-kind", "limit",
        ], bools: ["active-only"])
        let limit = try f.int("limit", min: 1) ?? 200
        let takes = try f.openDB(readOnly: true).fetchSpeakingAudioTakes(
            speakingSessionID: try f.int64("speaking-session-id"),
            speakingTurnID: try f.int64("speaking-turn-id"),
            reviewDrillID: try f.int64("review-drill-id"),
            sourceKind: f.str("source-kind"),
            activeOnly: f.flag("active-only"),
            limit: limit
        )
        try writeObj(["count": j(takes.count), "limit": j(limit), "takes": j(takes)])

    case "obs-runs":
        let f = try parseFlags(CLIFlags.obsWindowFlags.union(["run-id", "outcome", "attempt-group-id", "limit"]))
        let limit = try f.int("limit", min: 1) ?? 200, outcome = try f.enumFlag("outcome", as: ObsCaptureOutcome.self)
        let runs = try f.openDB(readOnly: true).fetchObservabilityRuns(
            since: f.str("since"), until: f.str("until"), sessionID: f.str("session-id"),
            runID: f.str("run-id"), outcome: outcome, attemptGroupID: f.str("attempt-group-id"), limit: limit
        )
        try writeObj(["count": j(runs.count), "limit": j(limit), "runs": j(runs)])

    case "obs-sessions":
        let f = try parseFlags(["db", "limit"]), limit = try f.int("limit", min: 1) ?? 50
        let sessions = try f.openDB(readOnly: true).fetchObservabilitySessions(limit: limit)
        try writeObj(["count": j(sessions.count), "limit": j(limit), "sessions": j(sessions)])

    case "obs-prune":
        let f = try parseFlags([
            "db", "ui-days", "perf-days", "audio-days", "capture-days", "input-days", "audio-events-days", "session-days",
            "max-ui-rows", "max-perf-rows", "max-audio-rows", "max-capture-rows", "max-input-rows", "max-audio-events-rows",
        ], bools: ["checkpoint"])
        let uiDays = try f.int("ui-days", min: 0), perfDays = try f.int("perf-days", min: 0)
        let audioDays = try f.int("audio-days", min: 0), captureDays = try f.int("capture-days", min: 0)
        let inputDays = try f.int("input-days", min: 0), audioEventsDays = try f.int("audio-events-days", min: 0)
        let sessionDays = try f.int("session-days", min: 0)
        let maxUIRows = try f.int("max-ui-rows", min: 0), maxPerfRows = try f.int("max-perf-rows", min: 0)
        let maxAudioRows = try f.int("max-audio-rows", min: 0), maxCaptureRows = try f.int("max-capture-rows", min: 0)
        let maxInputRows = try f.int("max-input-rows", min: 0), maxAudioEventsRows = try f.int("max-audio-events-rows", min: 0)
        let doCheckpoint = f.flag("checkpoint"), db = try f.openDB()
        let pruned = try db.pruneObservabilityTables(
            uiRetentionDays: uiDays, perfRetentionDays: perfDays, audioRetentionDays: audioDays,
            captureRetentionDays: captureDays, inputRetentionDays: inputDays, audioEventsRetentionDays: audioEventsDays,
            maxUIEventsRows: maxUIRows, maxPerfSamplesRows: maxPerfRows, maxAudioSpansRows: maxAudioRows,
            maxCaptureRunsRows: maxCaptureRows, maxInputEventsRows: maxInputRows, maxAudioEventsRows: maxAudioEventsRows,
            sessionRetentionDays: sessionDays
        )
        let checkpoint = doCheckpoint ? try db.checkpointWALPassive() : nil
        try writeObj([
            "ui_events_deleted": j(pruned.ui_events_deleted), "perf_samples_deleted": j(pruned.perf_samples_deleted),
            "audio_spans_deleted": j(pruned.audio_spans_deleted), "capture_runs_deleted": j(pruned.capture_runs_deleted),
            "input_events_deleted": j(pruned.input_events_deleted), "audio_events_deleted": j(pruned.audio_events_deleted),
            "sessions_deleted": j(pruned.sessions_deleted), "total_deleted": j(pruned.total_deleted),
            "incremental_vacuum_ran": j(pruned.incremental_vacuum_ran),
            "retention_days": [
                "ui": jo(uiDays), "perf": jo(perfDays), "audio": jo(audioDays), "capture": jo(captureDays),
                "inputs": jo(inputDays), "audio_events": jo(audioEventsDays), "sessions": jo(sessionDays),
            ],
            "max_rows": [
                "ui": jo(maxUIRows), "perf": jo(maxPerfRows), "audio": jo(maxAudioRows), "capture": jo(maxCaptureRows),
                "inputs": jo(maxInputRows), "audio_events": jo(maxAudioEventsRows),
            ],
            "checkpoint_requested": j(doCheckpoint), "wal_checkpoint": jo(checkpoint),
        ])

    case "obs-crash-reports":
        try handleObsCrashReports(args: args)

    case "obs-record-batch":
        try handleObsRecordBatch(args: args)

    case "obs-audit-draft":
        let f = try parseFlags(["db"]), inp = try JSONInput.fromStdin()
        let attachmentStore = expandOptionalPath(f.str("db")).map { AttachmentStore(databasePath: $0) }
        let rawMode = try inp.reqStr("mode"), draft: CaptureDraft
        switch trim(rawMode).lowercased() {
        case "objective":
            let skillRaw = trim(inp.str("skill") ?? "listening").lowercased()
            guard let skill = Skill(rawValue: skillRaw), skill == .listening || skill == .reading else {
                throw CLIError.invalidArgument("obs-audit-draft objective requires listening or reading skill")
            }
            let items = try inp.decodeArray(CapturedQuestionDraft.self, forKey: "items")
            draft = .objectiveTest(.init(
                skill: skill, testName: inp.str("test_name") ?? "Audit Test",
                rawScore: inp.int("raw_score") ?? items.filter(\.isCorrect).count, bandScore: inp.dbl("band_score"),
                totalQuestions: inp.int("total_questions") ?? items.count, partBreakdown: [:],
                items: items, materials: try inp.decodeArray(PracticeMaterialDraft.self, forKey: "materials")
            ))
        case "writing":
            let tt = try parseEnum(trim(inp.str("task_type") ?? "task1").lowercased(), WritingTaskType.init(rawValue:), label: "writing task_type")
            draft = .writing(.init(
                taskType: tt, testName: inp.str("test_name") ?? "Audit Writing", promptText: inp.str("prompt_text") ?? "",
                essayText: inp.str("essay_text") ?? "", wordCount: inp.int("word_count") ?? 0,
                imageUrl: inp.str("image_url") ?? "", imagePath: inp.str("image_path") ?? "",
                extraImageUrls: inp.strings("extra_image_urls"), extraImagePaths: inp.strings("extra_image_paths")
            ))
        case "speaking":
            draft = .speaking(.init(
                topicTitle: inp.str("topic_title") ?? inp.str("test_name") ?? "Audit Speaking",
                partScope: inp.str("part_scope") ?? "", practicedDate: inp.str("practiced_date") ?? DateFormatting.todayISODate(),
                questions: try inp.decodeArray(CapturedSpeakingQuestionDraft.self, forKey: "questions"),
                captureFingerprint: "", sourceUrl: inp.str("source_url") ?? ""
            ))
        case "snapshot":
            draft = .snapshot(.init(
                sourceUrl: inp.str("source_url") ?? "https://ielts.koolearn.com/test",
                pageTitle: inp.str("page_title") ?? "", skillHint: inp.str("skill_hint") ?? "unknown",
                payloadJson: inp.str("payload_json") ?? "{}",
                status: RawCaptureStatus(rawValue: trim(inp.str("status") ?? "pending").lowercased()) ?? .pending
            ))
        default:
            throw CLIError.invalidArgument("Unsupported obs-audit-draft mode '\(rawMode)'")
        }
        try writeJSON(CaptureQualityAuditor.audit(
            draft: draft, richnessBefore: inp.int("richness_before"), failedMediaDownloads: inp.int("failed_media_downloads") ?? 0,
            attachmentStore: attachmentStore, checkLocalMediaCache: inp.bool("check_local_media_cache") ?? true
        ))

    case "obs-prune-raw-captures":
        let f = try parseFlags(["db", "older-than-days", "keep-latest-clean"])
        try writeJSON(try f.openDB().pruneOldCleanRawCaptures(
            olderThanDays: try f.int("older-than-days", min: 0) ?? 14, keepLatestClean: try f.int("keep-latest-clean", min: 0) ?? 20
        ))

    case "bench":
        try writeJSON(try runBenchmarkSubcommand(args: args))

    default:
        throw CLIError.unknownSubcommand(subcommand)
    }
}

private func exitWithStderrError(
    _ payload: [String: JSONVal],
    fallback: String,
    category: ObsErrorCategory,
    errorType: String,
    targetType: String? = nil,
    recordId: Int64? = nil,
    alignmentErrorCount: Int? = nil
) -> Never {
    if !cliContext.failureRecorded {
        logCLIFailure(
            subcommand: cliContext.subcommand,
            category: category,
            errorType: errorType,
            errorMessage: fallback,
            durationMs: cliContext.elapsedMs(),
            targetType: targetType,
            recordId: recordId,
            alignmentErrorCount: alignmentErrorCount
        )
        cliContext.failureRecorded = true
    }
    if var data = try? cliJSONEncoder.encode(JSONVal.object(payload)) {
        data.append(0x0A)
        try? FileHandle.standardError.write(contentsOf: data)
    } else if let fb = "error: \(fallback)\n".data(using: .utf8) {
        try? FileHandle.standardError.write(contentsOf: fb)
    }
    exit(1)
}

do {
    try runCLI()
} catch let cliErr as CLIError {
    let (category, errorType) = classifyCLIError(cliErr)
    if case .strictAlignmentFailed(let message, let alignmentErrors, let targetType, let recordId) = cliErr {
        var payload: [String: JSONVal] = ["error": j(message), "alignment_errors": j(alignmentErrors)]
        if let targetType { payload["target_type"] = j(targetType) }
        if let recordId { payload["record_id"] = j(recordId) }
        exitWithStderrError(
            payload, fallback: message, category: category, errorType: errorType,
            targetType: targetType, recordId: recordId, alignmentErrorCount: alignmentErrors.count
        )
    }
    let msg = cliErr.errorDescription ?? String(describing: cliErr)
    exitWithStderrError(["error": j(msg)], fallback: msg, category: category, errorType: errorType)
} catch {
    let msg = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    let (category, errorType) = classifyCLIError(error)
    exitWithStderrError(["error": j(msg)], fallback: msg, category: category, errorType: errorType)
}
