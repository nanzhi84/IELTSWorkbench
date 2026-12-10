import AVFoundation
import CoreMedia
import Foundation
import IELTSData
import IELTSWeb
import SQLite3

// MARK: - Core CLI Infrastructure (Errors, JSON, Flags)

private enum CLIError: Error, LocalizedError {
    case missingSubcommand, unknownSubcommand(String), emptyInput, invalidArgument(String)

    var errorDescription: String? {
        switch self {
        case .missingSubcommand:
            return "Usage: ielts-cli <subcommand> [flags] (see CoreCLI/main.swift for supported subcommands)"
        case .unknownSubcommand(let cmd): return "Unknown subcommand: \(cmd)"
        case .emptyInput: return "Expected JSON payload on stdin."
        case .invalidArgument(let message): return message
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

private enum JSONVal: Encodable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    case null, array([JSONVal]), object([String: JSONVal]), raw(any Encodable)

    init(stringLiteral v: String) { self = .raw(v) }
    init(integerLiteral v: Int) { self = .raw(v) }
    init(floatLiteral v: Double) { self = .raw(v) }
    init(booleanLiteral v: Bool) { self = .raw(v) }
    init(nilLiteral: ()) { self = .null }
    init(arrayLiteral elements: JSONVal...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONVal)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .array(let v):
            var c = encoder.singleValueContainer()
            try c.encode(v)
        case .object(let dict):
            var c = encoder.container(keyedBy: AnyCodingKey.self)
            for (k, v) in dict { try c.encode(v, forKey: AnyCodingKey(k)) }
        case .raw(let v): try v.encode(to: encoder)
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
        return isWhitespaceOnly(data) ? nil : try parse(data)
    }
    static func parse(_ data: Data) throws -> JSONInput {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIError.invalidArgument("Expected JSON object payload.")
        }
        return JSONInput(raw: obj)
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    private func missing(_ k: String) -> CLIError { .invalidArgument("Missing or invalid field '\(k)'") }
    private func req<T>(_ k: String, _ value: T?) throws -> T {
        guard let v = value else { throw missing(k) }
        return v
    }

    func str(_ k: String) -> String? { raw[k] as? String }
    func reqStr(_ k: String) throws -> String { try req(k, str(k)) }
    func bool(_ k: String) -> Bool? { (raw[k] as? NSNumber).flatMap { Self.isBool($0) ? $0.boolValue : nil } }
    func reqBool(_ k: String) throws -> Bool { try req(k, bool(k)) }
    func dbl(_ k: String) -> Double? { (raw[k] as? NSNumber).flatMap { Self.isBool($0) ? nil : $0.doubleValue } }
    func reqDbl(_ k: String) throws -> Double { try req(k, dbl(k)) }
    func int64(_ k: String) -> Int64? {
        guard let n = raw[k] as? NSNumber, !Self.isBool(n) else { return nil }
        return n.doubleValue.rounded() == n.doubleValue ? n.int64Value : nil
    }
    func reqInt64(_ k: String) throws -> Int64 { try req(k, int64(k)) }
    func int(_ k: String) -> Int? { int64(k).flatMap(Int.init(exactly:)) }
    func reqInt(_ k: String) throws -> Int { try req(k, int(k)) }
    func strings(_ k: String) -> [String] { raw[k] as? [String] ?? [] }
    func doubles(_ k: String) -> [Double]? {
        guard let arr = raw[k] as? [Any] else { return nil }
        var out: [Double] = []
        for case let n as NSNumber in arr where !Self.isBool(n) { out.append(n.doubleValue) }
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
        if let i = int(k), let p = StudyClipPriority(rawValue: i) { return p }
        if let s = v as? String, let p = StudyClipPriority.parse(s) { return p }
        throw CLIError.invalidArgument("Unsupported priority value for '\(k)'")
    }

    func priorityFilter(_ k: String) throws -> ClipPriorityFilter? {
        guard let v = raw[k], !(v is NSNull) else { return nil }
        if let i = int(k), let p = StudyClipPriority(rawValue: i) { return ClipPriorityFilter(rawValue: p.code) }
        if let s = v as? String {
            let t = trim(s)
            return t.isEmpty ? nil : try parseEnum(t, ClipPriorityFilter.parse, label: "priority filter")
        }
        throw CLIError.invalidArgument("Unsupported priority filter value")
    }
}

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

    func str(_ key: String) -> String? { values[key] }
    func flag(_ key: String) -> Bool { bools.contains(key) }
    func int(_ key: String, min minVal: Int? = nil) throws -> Int? {
        guard let raw = values[key] else { return nil }
        guard let v = Int(raw), minVal.map({ v >= $0 }) ?? true else {
            throw CLIError.invalidArgument("Invalid value for --\(key): '\(raw)'")
        }
        return v
    }
    func int64(_ key: String) throws -> Int64? {
        guard let raw = values[key] else { return nil }
        guard let v = Int64(raw) else { throw CLIError.invalidArgument("Invalid value for --\(key): '\(raw)'") }
        return v
    }
    func parsedIdOrPositional(subcommand: String) throws -> Int64? {
        var id = try int64("id")
        for token in positionals {
            if id == nil, let v = Int64(token) { id = v }
            else { throw CLIError.invalidArgument("Unknown argument for \(subcommand): '\(token)'") }
        }
        return id
    }
    func parsedPriority() throws -> StudyClipPriority? {
        try str("priority").map { raw in
            guard let v = StudyClipPriority.parse(raw) else {
                throw CLIError.invalidArgument("Invalid value for --priority: '\(raw)' (expected 0|1|2|3|unrated|low|medium|high)")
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
private func readOptionalStdinData() throws -> Data { try FileHandle.standardInput.readToEnd() ?? Data() }
private func readStdinData() throws -> Data {
    let data = try readOptionalStdinData()
    guard !data.isEmpty else { throw CLIError.emptyInput }
    return data
}
private func readInputData(file: String?) throws -> Data {
    if let file { return try Data(contentsOf: URL(fileURLWithPath: (file as NSString).expandingTildeInPath)) }
    return try readStdinData()
}
private func isWhitespaceOnly(_ data: Data) -> Bool {
    data.isEmpty || (String(data: data, encoding: .utf8).map { trim($0).isEmpty } ?? false)
}
private func writeJSON<T: Encodable>(_ value: T) throws {
    var data = try cliJSONEncoder.encode(value)
    data.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: data)
}
private func writeObj(_ dict: [String: JSONVal]) throws { try writeJSON(JSONVal.object(dict)) }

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
private func reviewSource(hasStructured: Bool, hasFallback: Bool) -> String {
    hasStructured ? "structured" : (hasFallback ? "fallback" : "none")
}
private func buildClipNavFilter(skill: Skill?, sourceTest: String?, unclassified: Bool) -> ClipNavigationFilter {
    guard let skill else { return .all }
    if unclassified { return .unclassified(skill: skill) }
    if let src = sourceTest.map(trim), !src.isEmpty { return .source(skill: skill, sourceTest: src) }
    return .skill(skill)
}

private struct SpeakingAudioSources: Decodable {
    let questionAudioSourceFile: String?
    let userAudioSourceFile: String?
    let modelAnswerAudioSourceFile: String?
    private enum CodingKeys: String, CodingKey {
        case questionAudioSourceFile = "question_audio_source_file"
        case userAudioSourceFile = "user_audio_source_file"
        case modelAnswerAudioSourceFile = "model_answer_audio_source_file"
    }
}

private struct WithAudio<T: Decodable>: Decodable {
    let item: T
    let audio: SpeakingAudioSources
    init(from d: Decoder) throws {
        item = try T(from: d)
        audio = try SpeakingAudioSources(from: d)
    }
}

// MARK: - Domain JSON Builders

private func diagnosticsJSON(_ d: DashboardDiagnostics) -> JSONVal {
    func errArr(_ list: [ErrorTypeStat]) -> JSONVal {
        .array(list.map {
            ["error_type": j($0.errorType), "display_name": j($0.displayName),
             "short_name": j($0.shortName), "count": j($0.count), "percentage": j($0.ratio)]
        })
    }
    func partArr(_ list: [PartAccuracyStat]) -> JSONVal {
        .array(list.map {
            ["part": j($0.part), "label": j($0.label), "correct": j($0.correctCount),
             "total": j($0.totalCount), "accuracy": j($0.accuracy)]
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
    let effective = decoded ?? sub.effectiveReview
    let source = reviewSource(hasStructured: decoded != nil, hasFallback: effective != nil)
    let errors = effective?.validateAlignment(against: sub.essayText) ?? []
    let subJSON: JSONVal = [
        "id": j(sub.id), "task_type": j(sub.taskType.rawValue), "primary_criterion_code": j(sub.taskType.primaryCriterionCode),
        "test_name": j(sub.testName), "status": j(sub.status.rawValue), "word_count": j(sub.wordCount),
        "duration_sec": j(sub.durationSec), "band_overall": jo(sub.bandOverall), "tr_score": jo(sub.trScore),
        "cc_score": jo(sub.ccScore), "lr_score": jo(sub.lrScore), "gra_score": jo(sub.graScore),
        "image_path": j(sub.imagePath), "created_at": j(sub.createdAt), "graded_at": jo(sub.gradedAt),
    ]
    return ([
        "submission": subJSON, "has_review_json": j(decoded != nil), "review_source": j(source),
        "effective_review": jo(effective), "alignment_errors": j(errors),
    ], decoded != nil, source, errors)
}

private func speakingInspectInfo(
    session: SpeakingSession, turns: [SpeakingTurn], store: AttachmentStore
) -> (json: JSONVal, hasReview: Bool, errors: [String]) {
    func putAudio(_ pfx: String, url: String?, local: String, dur: Double?, into obj: inout [String: JSONVal]) {
        let existing = store.existingFileURL(forRelativePath: local)
        if let url { obj["\(pfx)_url"] = j(url) }
        obj["\(pfx)_local_path"] = j(local)
        obj["\(pfx)_abs_path"] = jo((existing ?? store.resolveAbsoluteURL(forRelativePath: local))?.path)
        obj["\(pfx)_exists"] = j(existing != nil)
        obj["\(pfx)_duration_sec"] = jo(dur)
    }

    let decoded = session.decodedReview
    let source = reviewSource(hasStructured: decoded != nil, hasFallback: !trim(session.summaryMd).isEmpty)
    var allErrors: [String] = []
    let turnJSONs: [JSONVal] = turns.map { t in
        let dec = t.decodedAnalysis
        let eff = dec ?? t.effectiveAnalysis
        let errs = eff?.validateAlignment(against: t.userTranscript, modelAnswerText: t.modelAnswerText) ?? []
        for e in errs { allErrors.append("Turn #\(t.id) (P\(t.part) Q\(t.turnOrder)): \(e)") }
        var obj: [String: JSONVal] = [
            "id": j(t.id), "session_id": j(t.sessionId), "part": j(t.part), "turn_order": j(t.turnOrder),
            "source_question_key": j(t.sourceQuestionKey), "examiner_question": j(t.examinerQuestion),
            "user_transcript": j(t.userTranscript), "turn_feedback": j(t.turnFeedback), "has_analysis_json": j(dec != nil),
            "analysis_source": j(reviewSource(hasStructured: dec != nil, hasFallback: eff != nil)),
            "effective_analysis": jo(eff), "alignment_errors": j(errs), "model_answer_text": j(t.modelAnswerText),
            "needs_agy_review": j(t.needsAgyReview), "recorded_at": jo(t.recordedAt),
            "created_at": j(t.createdAt), "updated_at": j(t.updatedAt),
        ]
        putAudio("question_audio", url: t.questionAudioUrl, local: t.questionAudioLocalPath, dur: t.questionAudioDurationSec, into: &obj)
        putAudio("user_audio", url: t.userAudioUrl, local: t.userAudioLocalPath, dur: t.userAudioDurationSec, into: &obj)
        putAudio("model_answer_audio", url: nil, local: t.modelAnswerAudioLocalPath, dur: t.modelAnswerAudioDurationSec, into: &obj)
        return .object(obj)
    }
    let sessionJSON: JSONVal = [
        "id": j(session.id), "practiced_date": j(session.practicedDate), "topic_title": j(session.topicTitle),
        "part_scope": j(session.partScope), "duration_min": j(session.durationMin), "status": j(session.status.rawValue),
        "band_overall": jo(session.bandOverall), "fc_score": jo(session.fcScore), "lr_score": jo(session.lrScore),
        "gra_score": jo(session.graScore), "p_score": jo(session.pScore), "summary_md": j(session.summaryMd),
        "source_site": j(session.sourceSite), "capture_fingerprint": j(session.captureFingerprint),
        "source_url": j(session.sourceUrl), "graded_at": jo(session.gradedAt),
        "created_at": j(session.createdAt), "updated_at": j(session.updatedAt),
    ]
    return ([
        "session": sessionJSON, "has_review_json": j(decoded != nil), "review_source": j(source),
        "effective_review": jo(decoded), "turns": .array(turnJSONs), "turn_count": j(turns.count),
        "recorded_turn_count": j(turns.filter(\.hasUserAudio).count),
        "pending_turn_count": j(turns.filter(\.needsAgyReview).count), "alignment_errors": j(allErrors),
    ], decoded != nil, allErrors)
}

// MARK: - Audio Probing & Ingestion Helpers

private func probeLocalAudioDurationSeconds(at fileURL: URL) -> Double? {
    if let f = try? AVAudioFile(forReading: fileURL),
       f.processingFormat.sampleRate.isFinite, f.processingFormat.sampleRate > 0, f.length > 0
    {
        let s = Double(f.length) / f.processingFormat.sampleRate
        if s.isFinite && s > 0 && s < 86_400 { return (s * 100).rounded() / 100 }
    }
    let sem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var value: Double? }
    let box = Box()
    Task.detached(priority: .userInitiated) {
        defer { sem.signal() }
        if let dur = try? await AVURLAsset(url: fileURL).load(.duration) {
            let s = CMTimeGetSeconds(dur)
            if s.isFinite && s > 0 && s < 86_400 { box.value = (s * 100).rounded() / 100 }
        }
    }
    _ = sem.wait(timeout: .now() + 5.0)
    return box.value
}

private func isClearedJSONObject(_ raw: String) -> Bool {
    let t = trim(raw)
    if t.isEmpty || t == "{}" { return true }
    return (t.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?.isEmpty ?? false
}

@discardableResult
private func validateAudioSourceFileReadable(rawPath: String) throws -> URL {
    let t = trim(rawPath)
    guard !t.isEmpty else { throw CLIError.invalidArgument("Audio source file path must not be empty.") }
    let expanded = (t as NSString).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded).standardizedFileURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
        throw CLIError.invalidArgument("Audio source file not found: '\(expanded)'")
    }
    guard FileManager.default.isReadableFile(atPath: url.path) else {
        throw CLIError.invalidArgument("Audio source file is not readable: '\(expanded)'")
    }
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value, size <= 0 {
        throw CLIError.invalidArgument("Audio source file is empty: '\(expanded)'")
    }
    return url
}

private func validateOptionalAudioPaths(_ paths: [String?]) throws {
    for raw in paths { if let t = raw.map(trim), !t.isEmpty { try validateAudioSourceFileReadable(rawPath: t) } }
}

private func applyAudio(
    _ rawPath: String?, remote: String?, store: AttachmentStore, dur: inout Double?,
    ingested: inout [String], assign: (String) -> Void
) throws {
    guard let src = rawPath.map(trim), !src.isEmpty else { return }
    let url = try validateAudioSourceFileReadable(rawPath: src)
    let ext = trim(url.pathExtension)
    let prefExt = ext.isEmpty ? "mp3" : ext
    let rel = try remote.map(trim).flatMap { $0.isEmpty ? nil : $0 }.map {
        try store.saveAndRecordCachedMedia(fromFileURL: url, kind: .audio, preferredExtension: prefExt, remoteURL: $0)
    } ?? (try store.saveAttachment(fromFileURL: url, kind: .audio, preferredExtension: prefExt))
    if dur == nil { dur = probeLocalAudioDurationSeconds(at: store.existingFileURL(forRelativePath: rel) ?? url) }
    ingested.append(rel)
    assign(rel)
}

// MARK: - Zero-Reflection Sorted-Key UTF-8 Serializer for `ClipListResult`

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

    raw("{\"clips\":[")
    for (idx, c) in result.clips.enumerated() {
        if idx > 0 { buf.append(0x2C) }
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
        buf.append(0x7D)
    }
    raw("],\"skill_source_groups\":[")
    for (gIdx, g) in result.skillSourceGroups.enumerated() {
        if gIdx > 0 { buf.append(0x2C) }
        fStr("{\"skill\":", g.skill.rawValue)
        raw(",\"sources\":[")
        for (sIdx, src) in g.sources.enumerated() {
            if sIdx > 0 { buf.append(0x2C) }
            fNum("{\"count\":", src.count)
            fStr(",\"display_name\":", src.displayName)
            fBool(",\"is_unclassified\":", src.isUnclassified)
            fStr(",\"latest_created_at\":", src.latestCreatedAt)
            fStr(",\"skill\":", src.skill.rawValue)
            fStr(",\"source_test\":", src.sourceTest)
            buf.append(0x7D)
        }
        fNum("],\"total_count\":", g.totalCount)
        buf.append(0x7D)
    }
    raw("],\"test_groups\":[")
    for (tIdx, tg) in result.testGroups.enumerated() {
        if tIdx > 0 { buf.append(0x2C) }
        fNum("{\"count\":", tg.count)
        fStr(",\"source_test\":", tg.sourceTest)
        buf.append(0x7D)
    }
    fNum("],\"total_count\":", result.totalCount)
    raw("}\n")
    try FileHandle.standardOutput.write(contentsOf: buf)
}

// MARK: - Benchmark Runner

private final class ConcurrentStressAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var readOps = 0
    private(set) var writeOps = 0
    private(set) var busyErrors = 0
    private(set) var otherErrors = 0
    func recordRead() { lock.withLock { readOps += 1 } }
    func recordWrite() { lock.withLock { writeOps += 1 } }
    func recordError(_ err: Error) {
        let l = err.localizedDescription.lowercased()
        lock.withLock { if l.contains("busy") || l.contains("locked") { busyErrors += 1 } else { otherErrors += 1 } }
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
    var totalNs: UInt64 = 0
    for _ in 0..<runs {
        setup()
        let s = DispatchTime.now().uptimeNanoseconds
        try body()
        let e = DispatchTime.now().uptimeNanoseconds
        if e >= s { totalNs &+= (e - s) }
    }
    return Double(totalNs) / Double(runs) / 1000.0
}

private func benchSeedSyntheticSQLiteDatabase(at dbPath: String, clipCount: Int, logCount: Int, attemptsPerLog: Int) throws {
    _ = try DatabaseManager(path: dbPath)
    try withSQLite(dbPath) { db in
        func insertBatch(_ header: String, _ rows: inout [String]) throws {
            guard !rows.isEmpty else { return }
            try execSQLite(db, "\(header) VALUES \(rows.joined(separator: ","));")
            rows.removeAll(keepingCapacity: true)
        }
        try execSQLite(db, "PRAGMA busy_timeout = 5000; PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; BEGIN IMMEDIATE;")
        do {
            var rows: [String] = []
            let skills = ["listening", "reading", "writing", "speaking"]
            let errCodes = ["spelling_form", "distractor_trap", "missed_blank", "needs_review", "tfng_logic", "synonym_miss"]
            let logHdr = "INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, "
                + "band_score, total_questions, capture_fingerprint)"
            for i in 1...logCount {
                let isL = (i % 2 == 0)
                let totalQ = (i % 3 == 0) ? 40 : (isL ? 10 : 13)
                let rawScore = max(1, min(totalQ, (totalQ * (60 + (i % 30))) / 100))
                let bandSQL = (i % 3 == 0) ? String(format: "%.1f", 5.5 + Double(i % 5) * 0.5) : "NULL"
                let day = String(format: "2026-%02d-%02d", 1 + (i % 11), 1 + (i % 27))
                let base = "剑\(14 + i % 6) Test \(1 + (i / 4) % 4)"
                let skill = isL ? "listening" : "reading"
                let name = (i % 3 == 0) ? base : "\(base) \(isL ? "Part" : "Passage") \(1 + i % (isL ? 4 : 3))"
                rows.append("('\(day)','\(skill)','koolearn','\(name)',\(rawScore),\(bandSQL),\(totalQ),'bench-fp-\(i)')")
            }
            try insertBatch(logHdr, &rows)

            let qHdr = "INSERT INTO question_items (log_id, q_num, part, question_type, user_answer, correct_answer, "
                + "is_correct, is_guessed, auto_error_type)"
            for logIdx in 1...logCount {
                let maxPart = (logIdx % 2 == 0) ? 4 : 3
                for q in 1...attemptsPerLog {
                    let ok = ((logIdx + q) % 4 != 0) ? 1 : 0
                    let guess = (ok == 1 && q % 11 == 0) ? 1 : 0
                    let err = ok == 0 ? errCodes[(logIdx + q) % errCodes.count] : (guess == 1 ? "guessed_lucky" : "")
                    rows.append("(\(logIdx),\(q),\(1 + (q - 1) % maxPart),'gap_fill','ans\(q)','ans\(q)',\(ok),\(guess),'\(err)')")
                }
                if rows.count >= 500 { try insertBatch(qHdr, &rows) }
            }
            try insertBatch(qHdr, &rows)

            let cHdr = "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, note, "
                + "meaning, skill, source_test, is_mastered, recall_streak)"
            for c in 1...clipCount {
                let src = "剑\(15 + c % 5) Test \(1 + c % 4) Passage \(1 + c % 3)"
                let ctx = "Academic researchers consistently examine term_\(c) across longitudinal field studies."
                rows.append(
                    "('term_\(c)','\(ctx)',40,\(45 + String(c).count),'note \(c)','meaning \(c)',"
                        + "'\(skills[c % skills.count])','\(src)',\(c % 5 == 0 ? 1 : 0),\(c % 3))"
                )
                if rows.count >= 250 { try insertBatch(cHdr, &rows) }
            }
            try insertBatch(cHdr, &rows)
            try execSQLite(db, """
                INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status,
                    band_overall, tr_score, cc_score, lr_score, gra_score)
                VALUES ('task1', '剑18 Test 1 Task 1', 'The chart illustrates energy usage.',
                        'Overall, renewable energy rose sharply.', 182, 'graded', 6.5, 6.5, 6.5, 6.5, 6.0),
                       ('task2', '剑18 Test 1 Task 2', 'Some believe remote work improves productivity.',
                        'Although remote work offers flexibility, collaboration remains vital.', 278, 'graded', 7.0, 7.0, 7.0, 7.0, 6.5);
                INSERT INTO speaking_sessions (practiced_date, topic_title, duration_min,
                    band_overall, fc_score, lr_score, gra_score, p_score)
                VALUES ('2026-12-01', 'Urban Transport', 14, 6.5, 6.5, 6.5, 6.0, 6.5);
                INSERT INTO plans (is_active, speaking_focus_json) VALUES (1, '{}');
                INSERT INTO plan_tasks (plan_id, sort_order, skill, title, is_done)
                VALUES (1, 1, 'listening', 'Review Part 3 distractors', 0), (1, 2, 'reading', 'Drill TFNG logic', 1);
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
    let iterations = try flags.int("iterations", min: 1) ?? 50
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("ielts-bench-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let envRaw = ProcessInfo.processInfo.environment["IELTS_DB_PATH"].map(trim)
    let envPath = envRaw.flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
    let targetDbPath: String
    if let req = flags.str("db").map(trim), !req.isEmpty {
        targetDbPath = (req as NSString).expandingTildeInPath
    } else if let envPath, fm.fileExists(atPath: envPath) {
        targetDbPath = envPath
    } else {
        targetDbPath = tempDir.appendingPathComponent("synthetic_stress.db").path
        try benchSeedSyntheticSQLiteDatabase(at: targetDbPath, clipCount: 500, logCount: 60, attemptsPerLog: 34)
    }

    let db = try DatabaseManager(path: targetDbPath)
    let coldRuns = max(3, min(iterations, 10))
    func measureColdHot(reset: () -> Void, _ op: () throws -> Void) rethrows -> JSONVal {
        let cold = try benchMeanMicros(coldRuns, setup: reset, op)
        try op()
        let hot = try benchMeanMicros(iterations, op)
        let sh = max(hot, 0.001)
        return [
            "cold_us": j(benchFinite(cold)), "hot_us": j(benchFinite(hot)),
            "speedup_x": j(benchFinite(max(cold, 0.001) / sh)), "ops_per_sec": j(benchFinite(1_000_000.0 / sh)),
        ]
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
        (4, "plastic", "ceramic", false, false,
         "Early vessels were primarily fired from local clay into durable ceramic containers."),
    ]
    let batch: [ListeningClassificationInput] = (1...batchSize).map { i in
        let t = templates[i % 8]
        return .init(qNum: i, part: t.0, userAnswer: t.1, correctAnswer: t.2, isCorrect: t.3, isGuessed: t.4, transcriptExcerpt: t.5)
    }
    let classifyUs = benchMeanMicros(coldRuns) { _ = ErrorClassifier.classifyListening(batch) }
    let classifyOps = Double(batchSize) / max(classifyUs / 1_000_000.0, 1e-9)

    let stressDbPath = tempDir.appendingPathComponent("rw_stress.db").path
    try benchSeedSyntheticSQLiteDatabase(at: stressDbPath, clipCount: 120, logCount: 12, attemptsPerLog: 20)
    let stressDB = try DatabaseManager(path: stressDbPath)
    let readerCount = 4
    let stats = ConcurrentStressAccumulator()
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "com.ieltsworkbench.bench.stress", qos: .userInitiated, attributes: .concurrent)

    let stressStart = DispatchTime.now().uptimeNanoseconds
    for rIdx in 0..<readerCount {
        group.enter()
        queue.async {
            defer { group.leave() }
            for op in 0..<max(25, iterations) {
                do {
                    switch (rIdx + op) % 4 {
                    case 0: _ = try stressDB.fetchDashboardSnapshot()
                    case 1: _ = try stressDB.fetchStudyClips(mastered: .all, filter: .all)
                    case 2: _ = try stressDB.fetchPracticeLogs(skill: nil)
                    default: _ = try stressDB.fetchObjectiveSet()
                    }
                    stats.recordRead()
                } catch { stats.recordError(error) }
            }
        }
    }
    group.enter()
    queue.async {
        defer { group.leave() }
        for op in 0..<max(20, iterations) {
            do {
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
            } catch { stats.recordError(error) }
        }
    }
    group.wait()
    let stressEnd = DispatchTime.now().uptimeNanoseconds
    let stressUs = Double(stressEnd >= stressStart ? (stressEnd - stressStart) : 1) / 1000.0
    let stressOps = Double(stats.readOps + stats.writeOps) / max(stressUs / 1_000_000.0, 1e-9)

    let externalOK = (try? { () throws -> Bool in
        _ = try stressDB.fetchSettings()
        let before = try stressDB.fetchStudyClips(mastered: .all, filter: .all)
        try withSQLite(stressDbPath) { extDB in
            try execSQLite(extDB, """
                PRAGMA busy_timeout = 5000;
                INSERT INTO settings (key, value, updated_at)
                VALUES ('__external_probe__', 'ext_commit_v2', datetime('now', 'localtime'))
                ON CONFLICT(key) DO UPDATE SET value = 'ext_commit_v2', updated_at = datetime('now', 'localtime');
                INSERT INTO study_clips (selected_text, context_sentence, skill, source_test)
                VALUES ('ubiquitous_ext_probe',
                        'External process wrote ubiquitous_ext_probe directly to SQLite.', 'reading', 'External Probe');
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
            "error_classifier_batch": [
                "batch_size": j(batchSize), "cold_us": j(benchFinite(classifyUs)),
                "hot_us": j(benchFinite(classifyUs)), "speedup_x": 1.0, "ops_per_sec": j(benchFinite(classifyOps)),
            ],
            "concurrent_rw_stress": [
                "readers": j(readerCount), "writers": 1, "total_read_ops": j(stats.readOps),
                "total_write_ops": j(stats.writeOps), "busy_errors": j(stats.busyErrors),
                "other_errors": j(stats.otherErrors), "errors": j(stats.busyErrors + stats.otherErrors),
                "cold_us": j(benchFinite(stressUs)), "hot_us": j(benchFinite(stressUs)),
                "speedup_x": 1.0, "ops_per_sec": j(benchFinite(stressOps)),
            ],
        ],
    ]
}

// MARK: - Subcommand Handlers (Speaking / Observability)

private func handleSpeakingReviewUpdate(args: [String]) throws {
    let flags = try CLIFlags.parse(
        args: args, subcommand: "speaking-review-update", valueFlags: ["db", "id", "input-file"], boolFlags: ["strict"]
    )
    guard let targetId = try flags.int64("id") else { throw CLIError.invalidArgument("speaking-review-update requires --id <id>") }
    let data = try readInputData(file: flags.str("input-file"))
    var domain = try cliJSONDecoder.decode(SpeakingSessionReviewUpdate.self, from: data)
    let turnItems = try JSONInput.parse(data).decodeArray(WithAudio<SpeakingTurnReviewUpdate>.self, forKey: "turns")
    let db = try DatabaseManager(path: flags.str("db"))
    guard let bundle = try db.fetchSpeakingSessionBundle(id: targetId) else {
        throw CLIError.invalidArgument("Speaking session \(targetId) not found")
    }

    for (label, v) in [
        ("band_overall", domain.bandOverall), ("fc_score", domain.fcScore), ("lr_score", domain.lrScore),
        ("gra_score", domain.graScore), ("p_score", domain.pScore),
    ] where v.map({ !$0.isFinite || !(0.0...9.0).contains($0) }) ?? false {
        throw CLIError.invalidArgument("Speaking \(label) \(v ?? 0) is out of range 0.0...9.0")
    }

    let existingTurns = bundle.turns
    let turnsById = Dictionary(uniqueKeysWithValues: existingTurns.map { ($0.id, $0) })
    var turnsByKey: [String: SpeakingTurn] = [:]
    for t in existingTurns {
        let k = trim(t.sourceQuestionKey)
        if !k.isEmpty && turnsByKey[k] == nil { turnsByKey[k] = t }
    }

    var preflight: [String] = []
    if let revStr = try domain.resolvedReviewJSON(), !isClearedJSONObject(revStr),
       SpeakingSessionReviewPayload.decode(from: revStr) == nil
    { preflight.append("Session review_json is not valid SpeakingSessionReviewPayload JSON") }

    for (idx, wrap) in turnItems.enumerated() {
        let u = wrap.item
        let key = trim(u.sourceQuestionKey ?? "")
        let matched: SpeakingTurn?
        if let tid = u.turnId {
            guard let found = turnsById[tid] else {
                throw CLIError.invalidArgument("Speaking turn_id \(tid) does not exist in session \(targetId)")
            }
            matched = found
        } else {
            matched = (!key.isEmpty ? turnsByKey[key] : nil) ?? u.part.flatMap { part in
                u.turnOrder.flatMap { order in
                    existingTurns.first {
                        let ck = trim($0.sourceQuestionKey)
                        return $0.part == part && $0.turnOrder == order && (key.isEmpty || ck.isEmpty || ck == key)
                    }
                }
            }
        }
        if matched == nil && trim(u.examinerQuestion ?? "").isEmpty {
            throw CLIError.invalidArgument("Speaking turn update #\(idx) did not match an existing turn and lacks examiner_question.")
        }
        try validateOptionalAudioPaths([
            wrap.audio.questionAudioSourceFile, wrap.audio.userAudioSourceFile, wrap.audio.modelAnswerAudioSourceFile,
        ])

        let label = matched.map { "Turn #\($0.id) (P\($0.part) Q\($0.turnOrder))" } ?? "Turn update[\(idx)]"
        var payload: SpeakingTurnAnalysisPayload?
        if let explicit = u.analysisPayload {
            payload = explicit.isEmpty ? nil : explicit
        } else if let jsonStr = try u.resolvedAnalysisJSON() {
            if !isClearedJSONObject(jsonStr) {
                payload = SpeakingTurnAnalysisPayload.decode(from: jsonStr)
                if payload == nil { preflight.append("\(label): analysis_json is not valid SpeakingTurnAnalysisPayload JSON") }
            }
        } else if (u.userTranscript != nil || u.modelAnswerText != nil), let old = matched?.analysisJSON, !isClearedJSONObject(old) {
            payload = SpeakingTurnAnalysisPayload.decode(from: old)
        }
        if let payload {
            preflight.append(contentsOf: payload.validateAlignment(
                against: u.userTranscript ?? matched?.userTranscript ?? "",
                modelAnswerText: u.modelAnswerText ?? matched?.modelAnswerText ?? ""
            ).map { "\(label): \($0)" })
        }
    }
    if flags.flag("strict") && !preflight.isEmpty {
        let joined = preflight.joined(separator: "; ")
        throw CLIError.invalidArgument("Strict alignment validation failed: \(joined)")
    }

    var ingested: [String] = []
    domain.turns = try turnItems.map { wrap in
        var u = wrap.item
        try applyAudio(wrap.audio.questionAudioSourceFile, remote: u.questionAudioUrl, store: db.attachmentStore,
                       dur: &u.questionAudioDurationSec, ingested: &ingested) { u.questionAudioLocalPath = $0 }
        try applyAudio(wrap.audio.userAudioSourceFile, remote: u.userAudioUrl, store: db.attachmentStore,
                       dur: &u.userAudioDurationSec, ingested: &ingested) { u.userAudioLocalPath = $0 }
        try applyAudio(wrap.audio.modelAnswerAudioSourceFile, remote: nil, store: db.attachmentStore,
                       dur: &u.modelAnswerAudioDurationSec, ingested: &ingested) { u.modelAnswerAudioLocalPath = $0 }
        return u
    }
    let res = try db.updateSpeakingReview(sessionId: targetId, update: domain)
    let inspected = speakingInspectInfo(session: res.session, turns: res.turns, store: db.attachmentStore)
    try writeObj([
        "id": j(targetId), "updated": true, "status": j(res.session.status.rawValue), "linked_log_id": jo(res.linkedLogId),
        "turns_updated": j(res.turnsUpdated), "has_review_json": j(inspected.hasReview),
        "alignment_errors": j(inspected.errors), "ingested_audio_paths": j(ingested),
    ])
}

private func handleObsRecordBatch(args: [String]) throws {
    let flags = try CLIFlags.parse(args: args, subcommand: "obs-record-batch", valueFlags: ["db"])
    let inp = try JSONInput.fromStdin()
    let db = try DatabaseManager(path: flags.str("db"))
    _ = try db.fetchSettings()
    let epochBefore = db.currentMutationEpoch
    let recorder = ObservabilityRecorder(
        database: db, sessionId: inp.str("session_id") ?? UUID().uuidString.lowercased(),
        flushBatchSize: inp.int("flush_batch_size") ?? 20, flushIntervalSeconds: inp.dbl("flush_interval_sec") ?? 8.0,
        maxBufferedItems: inp.int("max_buffered_items") ?? 512
    )
    for ev in inp.dicts("ui_events") {
        recorder.recordUIEvent(.init(
            sessionId: ev.str("session_id") ?? "", ts: ev.str("ts") ?? "", rawEventType: try ev.reqStr("event_type"),
            entityType: ev.str("entity_type"), entityId: ev.str("entity_id"), durationMs: ev.int("duration_ms"),
            metaJSON: ev.str("meta_json")
        ))
    }
    var acceptedAudio = 0
    var droppedAudio = 0
    for sp in inp.dicts("audio_spans") {
        let ok = recorder.recordAudioSpan(.init(
            sessionId: sp.str("session_id") ?? "", ts: sp.str("ts") ?? "", logId: try sp.reqInt64("log_id"),
            partIndex: try sp.reqInt("part_index"), startSec: try sp.reqDbl("start_sec"), endSec: try sp.reqDbl("end_sec"),
            playbackRate: sp.dbl("playback_rate") ?? 1.0, trigger: try sp.reqStr("trigger")
        ))
        if ok { acceptedAudio += 1 } else { droppedAudio += 1 }
    }
    for r in inp.dicts("capture_runs") {
        recorder.recordCaptureRun(.init(
            runId: r.str("run_id") ?? "", sessionId: r.str("session_id") ?? "", ts: r.str("ts") ?? "",
            sourceUrl: try r.reqStr("source_url"), pageKind: try r.reqStr("page_kind"),
            captureFingerprint: r.str("capture_fingerprint"), rawOutcome: try r.reqStr("outcome"),
            jsRetries: r.int("js_retries") ?? 0, parseMs: r.dbl("parse_ms") ?? 0, mediaMs: r.dbl("media_ms") ?? 0,
            dbMs: r.dbl("db_ms") ?? 0, payloadBytes: r.int("payload_bytes") ?? 0,
            errorCode: r.str("error_code"), errorDetail: r.str("error_detail"), rawCaptureId: r.int64("raw_capture_id"),
            qualityJSON: r.str("quality_json"), anomaliesJSON: r.str("anomalies_json"),
            richnessBefore: r.int("richness_before"), richnessAfter: r.int("richness_after"), metaJSON: r.str("meta_json")
        ))
    }
    for s in inp.dicts("perf_samples") {
        recorder.recordPerfSample(.init(
            sessionId: s.str("session_id") ?? "", ts: s.str("ts") ?? "", rawSampleKind: try s.reqStr("sample_kind"),
            metricName: try s.reqStr("metric_name"), value: try s.reqDbl("value"),
            unit: try s.reqStr("unit"), metaJSON: s.str("meta_json")
        ))
    }

    final class BatchState: @unchecked Sendable {
        let lock = NSLock()
        var stopped = false
        var flushed = 0
        var before: ObservabilityRecorderStats?
        var after: ObservabilityRecorderStats?
    }
    let state = BatchState()
    let sem = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    if inp.bool("concurrent_readers") ?? false {
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while !state.lock.withLock({ state.stopped }) {
                    _ = try? db.fetchSettings()
                    _ = db.databaseChangeToken()
                    usleep(500)
                }
            }
        }
    }
    let waitMs = inp.int("wait_ms_before_flush") ?? 0
    let skipFlush = inp.bool("skip_explicit_flush") ?? false
    Task.detached(priority: .userInitiated) {
        if waitMs > 0 { try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000) }
        state.before = await recorder.stats()
        if !skipFlush { state.flushed = await recorder.flushNow() }
        state.after = await recorder.stats()
        sem.signal()
    }
    sem.wait()
    state.lock.withLock { state.stopped = true }
    group.wait()
    _ = try db.fetchSettings()
    guard let beforeStats = state.before, let afterStats = state.after else {
        throw CLIError.invalidArgument("Failed to collect recorder stats")
    }
    try writeObj([
        "session_id": j(recorder.sessionId), "accepted_audio_spans": j(acceptedAudio),
        "dropped_audio_spans": j(droppedAudio), "flushed_by_explicit_call": j(state.flushed),
        "stats_before_flush": j(beforeStats), "stats_after_flush": j(afterStats),
        "mutation_epoch_before": j(epochBefore), "mutation_epoch_after": j(db.currentMutationEpoch),
    ])
}

// MARK: - Main CLI Dispatch (All 52 Subcommands)

private func runCLI() throws {
    let args = CommandLine.arguments
    guard args.count >= 2 else { throw CLIError.missingSubcommand }
    let subcommand = args[1]

    switch subcommand {
    case "band":
        let inp = try JSONInput.fromStdin()
        let score = try BandCalculator.bandScore(skillName: try inp.reqStr("skill"), rawScore: try inp.reqInt("raw_score"))
        try writeObj(["band_score": j(score)])

    case "overall":
        try writeObj(["overall": j(try BandCalculator.overallBand(scores: try JSONInput.fromStdin().reqDoubles("scores")))])

    case "dashboard-overall":
        guard let sk = try JSONInput.fromStdin().dict("skills") else { throw CLIError.invalidArgument("Missing required field 'skills'") }
        try writeJSON(try BandCalculator.dashboardOverall(
            listening: sk.doubles("listening") ?? [], reading: sk.doubles("reading") ?? [],
            writing: sk.doubles("writing") ?? [], speaking: sk.doubles("speaking") ?? []
        ))

    case "classify-listening":
        let inputs = try cliJSONDecoder.decode([ListeningClassificationInput].self, from: try readStdinData())
        try writeJSON(ErrorClassifier.classifyListening(inputs))

    case "parse-capture":
        try writeJSON(try KoolearnCaptureParser.parse(payloadData: try readStdinData()))

    case "clip-upsert":
        let inp = try JSONInput.fromStdin()
        try writeJSON(try DatabaseManager().upsertStudyClip(
            selectedText: try inp.reqStr("selected_text"), contextSentence: try inp.reqStr("context_sentence"),
            highlightStart: inp.int("highlight_start") ?? 0, highlightEnd: inp.int("highlight_end") ?? 0,
            note: inp.str("note") ?? "", meaning: inp.str("meaning") ?? "", priority: try inp.priority("priority"),
            skill: try inp.str("skill").map(parseSkill) ?? .reading,
            sourceTest: inp.str("source_test") ?? "", sourceURL: inp.str("source_url") ?? ""
        ))

    case "clip-list":
        let f = args.count > 2 ? try CLIFlags.parse(
            args: args, subcommand: "clip-list",
            valueFlags: ["db", "mastered", "skill", "source-test", "priority", "sort"],
            boolFlags: ["unclassified", "navigation-mode"]
        ) : nil
        let inp = f == nil ? try JSONInput.fromStdin() : nil
        let skill = try parseOptionalSkill(f?.str("skill") ?? inp?.str("skill"))
        let src = f?.str("source-test") ?? inp?.str("source_test")
        let unclass = f?.flag("unclassified") ?? (inp?.bool("unclassified") == true)
        let navMode = f?.flag("navigation-mode") ?? (inp?.bool("navigation_mode") == true)
        let prio: ClipPriorityFilter = (try f.map {
            try $0.str("priority").map { try parseEnum($0, ClipPriorityFilter.parse, label: "priority") }
        } ?? (try inp?.priorityFilter("priority"))) ?? .all
        let mastered: ClipMasteredFilter = try (f?.str("mastered") ?? inp?.str("mastered")).map {
            try parseEnum(trim($0).lowercased(), ClipMasteredFilter.init(rawValue:), label: "mastered filter")
        } ?? .all
        let sort: ClipSortOrder = try (f?.str("sort") ?? inp?.str("sort")).map(trim).flatMap { $0.isEmpty ? nil : $0 }.map {
            try parseEnum($0, ClipSortOrder.parse, label: "sort order")
        } ?? .recentFirst
        let db = try DatabaseManager(path: f?.str("db"))
        let result = (unclass || navMode)
            ? try db.fetchStudyClips(
                mastered: mastered, filter: buildClipNavFilter(skill: skill, sourceTest: src, unclassified: unclass),
                priorityFilter: prio, sortOrder: sort
            )
            : try db.fetchStudyClips(mastered: mastered, skill: skill, sourceTest: src, priorityFilter: prio, sortOrder: sort)
        try writeClipListResultJSON(result)

    case "clip-toggle-mastered":
        let inp = try JSONInput.fromStdin()
        let clip = try DatabaseManager().toggleStudyClipMastered(id: try inp.reqInt64("id"), isMastered: try inp.reqBool("is_mastered"))
        try writeObj(["clip": j(clip)])

    case "clip-update-note":
        let inp = try JSONInput.fromStdin()
        let clip = try DatabaseManager().updateStudyClipNote(id: try inp.reqInt64("id"), note: try inp.reqStr("note"))
        try writeObj(["clip": j(clip)])

    case "clip-update-meaning":
        let inp = try JSONInput.fromStdin()
        let clip = try DatabaseManager().updateStudyClipMeaning(id: try inp.reqInt64("id"), meaning: try inp.reqStr("meaning"))
        try writeObj(["clip": j(clip)])

    case "clip-update-priority":
        let f = try CLIFlags.parse(
            args: args, subcommand: "clip-update-priority", valueFlags: ["db", "id", "priority"], allowPositional: true
        )
        let flagId = try f.parsedIdOrPositional(subcommand: "clip-update-priority")
        let flagPrio = try f.parsedPriority()
        let inp = (flagId == nil && flagPrio == nil) ? try JSONInput.fromStdin() : nil
        guard let id = try (inp?.reqInt64("id") ?? flagId) else {
            throw CLIError.invalidArgument("clip-update-priority requires --id <id> (or positional id)")
        }
        guard let prio = try (inp != nil ? inp?.priority("priority") : flagPrio) else {
            throw CLIError.invalidArgument(inp != nil
                ? "Missing required field 'priority'"
                : "clip-update-priority requires --priority <0|1|2|3|unrated|low|medium|high>")
        }
        try writeObj(["clip": j(try DatabaseManager(path: f.str("db")).updateStudyClipPriority(id: id, priority: prio))])

    case "clip-update":
        let f = try CLIFlags.parse(
            args: args, subcommand: "clip-update", valueFlags: ["db", "id", "note", "meaning", "priority"], allowPositional: true
        )
        let flagId = try f.parsedIdOrPositional(subcommand: "clip-update")
        let flagPrio = try f.parsedPriority()
        let useStdin = flagId == nil && f.str("note") == nil && f.str("meaning") == nil && flagPrio == nil
        let inp = useStdin ? try JSONInput.fromStdin() : nil
        guard let id = try (inp?.reqInt64("id") ?? flagId) else {
            throw CLIError.invalidArgument("clip-update requires --id <id> (or positional id)")
        }
        let note = useStdin ? inp?.str("note") : f.str("note")
        let meaning = useStdin ? inp?.str("meaning") : f.str("meaning")
        let prio = useStdin ? try inp?.priority("priority") : flagPrio
        guard note != nil || meaning != nil || prio != nil else {
            throw CLIError.invalidArgument(useStdin
                ? "clip-update payload requires at least one of note, meaning, or priority"
                : "clip-update requires at least one of --note, --meaning, or --priority")
        }
        let clip = try DatabaseManager(path: f.str("db")).updateStudyClip(id: id, note: note, meaning: meaning, priority: prio)
        try writeObj(["clip": j(clip)])

    case "clip-record-recall":
        let inp = try JSONInput.fromStdin()
        let outcome = try DatabaseManager().recordStudyClipRecall(
            id: try inp.reqInt64("id"), passed: try inp.reqBool("passed"),
            hadMissedEarlierInSprint: inp.bool("had_missed_earlier") ?? false,
            isEarlyCooldownPractice: inp.bool("is_early_cooldown") ?? false,
            now: try parseOptionalNow(inp.str("now"))
        )
        try writeObj(["clip": j(outcome.clip), "transition": j(outcome.transition)])

    case "clip-sprint-queue":
        let f = args.count > 2 ? try CLIFlags.parse(
            args: args, subcommand: "clip-sprint-queue",
            valueFlags: ["db", "skill", "source-test", "max-count", "now"],
            boolFlags: ["unclassified", "include-early-cooldown"]
        ) : nil
        let inp = f == nil ? try JSONInput.fromOptionalStdin() : nil
        let navFilter = buildClipNavFilter(
            skill: try parseOptionalSkill(f?.str("skill") ?? inp?.str("skill")),
            sourceTest: f?.str("source-test") ?? inp?.str("source_test"),
            unclassified: f?.flag("unclassified") ?? (inp?.bool("unclassified") == true)
        )
        let clips = try DatabaseManager(path: f?.str("db")).fetchClipsForConsolidation(filter: navFilter)
        let maxCount = (try f?.int("max-count") ?? inp?.int("max_count")) ?? StudyClipConsolidationEngine.defaultSprintMaxCount
        try writeJSON(StudyClipConsolidationEngine.buildSprintQueue(
            clips: clips, maxCount: maxCount, now: try parseOptionalNow(f?.str("now") ?? inp?.str("now")),
            includeEarlyCooldown: f?.flag("include-early-cooldown") ?? (inp?.bool("include_early_cooldown") == true)
        ))

    case "clip-mask-spoiler":
        let inp = try JSONInput.fromStdin()
        try writeObj(["masked": j(StudyClipConsolidationEngine.maskSpoiler(in: try inp.reqStr("text"), target: try inp.reqStr("target")))])

    case "clip-eval-answer":
        let inp = try JSONInput.fromStdin()
        try writeJSON(StudyClipConsolidationEngine.evaluateTypedAnswer(
            input: try inp.reqStr("input"), expected: try inp.reqStr("expected")
        ))

    case "clip-resolve-mode":
        let inp = try JSONInput.fromStdin()
        let id = try inp.reqInt64("id")
        let pref = inp.str("preference").flatMap(ConsolidationModePreference.init(rawValue:)) ?? .smart
        guard let clip = try DatabaseManager().fetchStudyClip(id: id) else { throw CLIError.invalidArgument("Study clip \(id) not found") }
        let mode = StudyClipConsolidationEngine.resolveMode(for: clip, preference: pref, isMuted: inp.bool("is_muted") ?? false)
        let meta = StudyClipConsolidationEngine.prepareMetadata(for: clip)
        try writeObj([
            "mode": j(mode.rawValue), "requires_typing": j(mode.requiresTyping),
            "surrounding_word_count": j(meta.surroundingWordCount), "has_usable_cloze_context": j(meta.hasUsableClozeContext),
            "is_full_sentence": j(meta.isFullSentence), "has_distinct_context_sentence": j(meta.hasDistinctContextSentence),
            "cloze": j(meta.cloze),
        ])

    case "clip-delete":
        try writeObj(["deleted": j(try DatabaseManager().deleteStudyClip(id: try JSONInput.fromStdin().reqInt64("id")))])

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
        let entry = LocalDictionaryFormatter.parse(
            definition: try inp.reqStr("definition"), queriedTerm: term, preferredAccent: accent
        )
        try writeObj([
            "entry": jo(entry), "normalized_query": j(normalized),
            "fallback_candidates": j(LocalDictionaryFormatter.fallbackQueryCandidates(for: normalized)),
            "dictionary_url": jo(LocalDictionaryFormatter.dictionaryAppURL(for: term)?.absoluteString),
            "menu_title_term": jo(inp.str("menu_title").flatMap(LocalDictionaryFormatter.extractTermFromLookupMenuTitle)),
        ])

    case "dashboard-diagnostics":
        _ = try readOptionalStdinData()
        try writeJSON(diagnosticsJSON(try DatabaseManager().fetchDashboardDiagnostics()))

    case "dashboard-snapshot":
        _ = try readOptionalStdinData()
        let snap = try DatabaseManager().fetchDashboardSnapshot()
        try writeObj([
            "overall": jo(snap.overallResult.overall), "skills": j(snap.overallResult.skills),
            "trend_points": .array(snap.trendPoints.map {
                ["log_id": j($0.logId), "practiced_date": j($0.practicedDate), "skill": j($0.skill.rawValue),
                 "band_score": j($0.bandScore), "test_name": j($0.testName)]
            }),
            "y_axis": j(BandCalculator.trendYAxisScale(for: snap.trendPoints.map(\.bandScore))),
            "diagnostics": diagnosticsJSON(snap.diagnostics),
        ])

    case "trend-y-axis":
        try writeJSON(BandCalculator.trendYAxisScale(for: try JSONInput.fromStdin().reqDoubles("scores")))

    case "practice-logs":
        let skillFilter = try parseOptionalSkill(try JSONInput.fromOptionalStdin()?.str("skill"))
        try writeObj(["logs": .array(try DatabaseManager().fetchPracticeLogs(skill: skillFilter).map {
            ["id": j($0.id), "practiced_date": j($0.practicedDate), "skill": j($0.skill.rawValue), "test_name": j($0.testName),
             "raw_score": jo($0.rawScore), "total_questions": j($0.totalQuestions), "band_score": jo($0.bandScore),
             "official_band_score": jo($0.officialBandScore), "is_single_section": j($0.isSingleSectionDrill),
             "raw_score_summary": jo($0.rawScoreSummary), "part_breakdown": j($0.partBreakdown)]
        })])

    case "capture-fingerprint-exists":
        try writeObj(["exists": j(try DatabaseManager().captureFingerprintExists(try JSONInput.fromStdin().reqStr("fingerprint")))])

    case "capture-richness":
        let r = try DatabaseManager().fetchPersistedCaptureRichness(forFingerprint: try JSONInput.fromStdin().reqStr("fingerprint"))
        try writeObj(["richness": r.map {
            ["tier": j($0.tier), "detail_score": j($0.detailScore),
             "essay_normalized_text": jo($0.essayNormalizedText), "has_uncached_media": j($0.hasUncachedMedia)]
        } ?? .null])

    case "save-capture":
        let draft = try KoolearnCaptureParser.parse(payloadData: try readStdinData())
        let savedId = try DatabaseManager().saveCaptureDraft(draft, allowClearGuessed: args.contains("--allow-clear-guessed"))
        let mode: String
        switch draft {
        case .objectiveTest: mode = "objective"
        case .writing: mode = "writing"
        case .speaking: mode = "speaking"
        case .snapshot: mode = "snapshot"
        }
        try writeObj(["id": j(savedId), "mode": j(mode)])

    case "resolve-reading-result-url":
        let inp = try JSONInput.fromStdin()
        try writeObj(["url": jo(KoolearnCaptureParser.resolveReadingResultURL(
            sourceUrl: inp.str("source_url") ?? "", captureFingerprint: inp.str("capture_fingerprint") ?? "",
            relatedClipSourceUrl: inp.str("related_clip_source_url")
        ))])

    case "resolve-objective-result-url":
        let inp = try JSONInput.fromStdin()
        let siblings: [(String, String)] = inp.dicts("sibling_clip_entries").compactMap {
            guard let t = $0.str("source_test"), let u = $0.str("source_url") else { return nil }
            return (t, u)
        }
        try writeObj(["url": jo(KoolearnCaptureParser.resolveObjectiveResultURL(
            skill: try parseSkill(try inp.reqStr("skill")), testName: inp.str("test_name") ?? "",
            sourceUrl: inp.str("source_url") ?? "", captureFingerprint: inp.str("capture_fingerprint") ?? "",
            relatedClipSourceUrl: inp.str("related_clip_source_url"), siblingClipEntries: siblings
        ))])

    case "backfill-candidates":
        let skillFilter = try parseOptionalSkill(try JSONInput.fromOptionalStdin()?.str("skill"))
        let db = try DatabaseManager()
        let logs = try db.fetchLogsNeedingMaterialBackfill(skill: skillFilter)
        var siblingsBySkill: [Skill: [(sourceTest: String, sourceUrl: String)]] = [:]
        var relatedBySkill: [Skill: [String: String]] = [:]
        let candidates: [JSONVal] = logs.map { log in
            if siblingsBySkill[log.skill] == nil {
                let loaded = (try? db.findRelatedStudyClipSourceUrls(skill: log.skill.rawValue)) ?? []
                var map: [String: String] = [:]
                for e in loaded {
                    let k = trim(e.sourceTest).lowercased()
                    if !k.isEmpty && map[k] == nil { map[k] = e.sourceUrl }
                }
                siblingsBySkill[log.skill] = loaded
                relatedBySkill[log.skill] = map
            }
            let normTest = trim(log.testName).lowercased()
            let resolved = KoolearnCaptureParser.resolveObjectiveResultURL(
                skill: log.skill, testName: log.testName, sourceUrl: log.sourceUrl, captureFingerprint: log.captureFingerprint,
                relatedClipSourceUrl: normTest.isEmpty ? nil : relatedBySkill[log.skill]?[normTest],
                siblingClipEntries: siblingsBySkill[log.skill] ?? []
            )
            return [
                "id": j(log.id), "skill": j(log.skill.rawValue), "test_name": j(log.testName),
                "capture_fingerprint": j(log.captureFingerprint), "source_url": j(log.sourceUrl), "resolved_url": jo(resolved),
            ]
        }
        try writeObj(["count": j(candidates.count), "logs": .array(candidates)])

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
        let minAge = try JSONInput.fromOptionalStdin()?.dbl("minimum_age_seconds") ?? 60.0
        try writeObj(["deleted": j(try DatabaseManager().pruneOrphanAttachments(minimumAgeSeconds: minAge))])

    case "attachment-index":
        let inp = try JSONInput.fromStdin()
        let action = try inp.reqStr("action")
        let store = AttachmentStore()
        var relPath: String? = nil
        var protected: [String]? = nil
        switch action.lowercased() {
        case "save":
            guard let ks = inp.str("kind"), let kind = AttachmentKind(rawValue: ks.lowercased()),
                  let b64 = inp.str("base64"), let data = Data(base64Encoded: b64)
            else { throw CLIError.invalidArgument("attachment-index save requires kind and base64.") }
            let rel = try store.saveAttachment(data: data, kind: kind, preferredExtension: inp.str("extension"))
            if let remote = inp.str("remote_url"), !trim(remote).isEmpty {
                try store.recordCachedMedia(remoteURL: remote, relativePath: rel)
            }
            relPath = rel
        case "save-file":
            guard let ks = inp.str("kind"), let kind = AttachmentKind(rawValue: trim(ks).lowercased()),
                  let rawSrc = inp.str("source_path").map(trim), !rawSrc.isEmpty
            else { throw CLIError.invalidArgument("attachment-index save-file requires kind and source_path.") }
            let expanded = (rawSrc as NSString).expandingTildeInPath
            let srcURL = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: srcURL.path, isDirectory: &isDir), !isDir.boolValue else {
                throw CLIError.invalidArgument("Source file not found: '\(expanded)'")
            }
            let prefExt = inp.str("extension") ?? (srcURL.pathExtension.isEmpty ? nil : srcURL.pathExtension)
            relPath = try inp.str("remote_url").map(trim).flatMap { $0.isEmpty ? nil : $0 }.map {
                try store.saveAndRecordCachedMedia(fromFileURL: srcURL, kind: kind, preferredExtension: prefExt, remoteURL: $0)
            } ?? (try store.saveAttachment(fromFileURL: srcURL, kind: kind, preferredExtension: prefExt))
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
        let inp = try JSONInput.fromOptionalStdin()
        let db = try DatabaseManager()
        let skill = try parseOptionalSkill(inp?.str("skill"))
        let firstMatch = try skill.flatMap {
            try db.fetchFirstLogIdMatching(
                skill: $0, onlyWrong: inp?.bool("only_wrong") ?? false,
                errorCode: inp?.str("error_code"), preferredLogId: inp?.int64("preferred_log_id")
            )
        }
        try writeObj([
            "backfill_count": j(try db.countLogsNeedingMaterialBackfill(skill: skill)),
            "clip_consolidation_count": j(try db.countClipsForConsolidation(filter: skill.map { .skill($0) } ?? .all)),
            "first_matching_log_id": jo(firstMatch),
        ])

    case "answers-match":
        let inp = try JSONInput.fromStdin()
        let ua = try inp.reqStr("user_answer")
        let ca = try inp.reqStr("correct_answer")
        try writeObj([
            "matched": j(ErrorClassifier.answersMatch(userAnswer: ua, correctAnswer: ca)),
            "variants": j(ErrorClassifier.normalizedAnswerVariants(from: ca)),
        ])

    case "legacy-recover":
        let logId = try JSONInput.fromStdin().reqInt64("log_id")
        let db = try DatabaseManager()
        let bundle = LegacyReviewRecovery.recoverGroups(
            for: try db.fetchQuestionItems(logId: logId), existingMaterials: try db.fetchPracticeMaterials(logId: logId)
        )
        try writeObj(["groups": j(bundle.groups)])

    case "writing-review-inspect":
        let f = try CLIFlags.parse(args: args, subcommand: "writing-review-inspect", valueFlags: ["db", "id"])
        let db = try DatabaseManager(path: f.str("db"))
        if let id = try f.int64("id") {
            guard let sub = try db.fetchWritingSubmission(id: id) else {
                throw CLIError.invalidArgument("Writing submission \(id) not found")
            }
            try writeJSON(writingInspectInfo(sub).json)
        } else {
            let items = try db.fetchWritingSubmissions().map { writingInspectInfo($0).json }
            try writeObj(["count": j(items.count), "items": .array(items)])
        }

    case "writing-review-update":
        let f = try CLIFlags.parse(args: args, subcommand: "writing-review-update", valueFlags: ["db", "id", "review-json-file"])
        guard let id = try f.int64("id") else { throw CLIError.invalidArgument("writing-review-update requires --id <id>") }
        guard let rawJSON = String(data: try readInputData(file: f.str("review-json-file")), encoding: .utf8) else {
            throw CLIError.invalidArgument("review_json input must be valid UTF-8")
        }
        let db = try DatabaseManager(path: f.str("db"))
        try db.updateWritingReviewJSON(id: id, reviewJSON: rawJSON)
        guard let updated = try db.fetchWritingSubmission(id: id) else {
            throw CLIError.invalidArgument("Writing submission \(id) not found after update")
        }
        let info = writingInspectInfo(updated)
        try writeObj([
            "id": j(id), "updated": true, "has_review_json": j(info.hasReview),
            "review_source": j(info.source), "alignment_errors": j(info.errors),
        ])

    case "speaking-review-inspect":
        let f = try CLIFlags.parse(args: args, subcommand: "speaking-review-inspect", valueFlags: ["db", "id"], boolFlags: ["pending"])
        let db = try DatabaseManager(path: f.str("db"))
        if let id = try f.int64("id") {
            guard let b = try db.fetchSpeakingSessionBundle(id: id) else {
                throw CLIError.invalidArgument("Speaking session \(id) not found")
            }
            try writeJSON(speakingInspectInfo(session: b.session, turns: b.turns, store: db.attachmentStore).json)
        } else {
            let pendingOnly = f.flag("pending")
            let items: [JSONVal] = try db.fetchSpeakingSessions().compactMap { s in
                let turns = try db.fetchSpeakingTurns(sessionId: s.id)
                if pendingOnly && !(s.status == .recorded || turns.contains(where: \.needsAgyReview)) { return nil }
                return speakingInspectInfo(session: s, turns: turns, store: db.attachmentStore).json
            }
            try writeObj(["count": j(items.count), "items": .array(items)])
        }

    case "speaking-review-update":
        try handleSpeakingReviewUpdate(args: args)

    case "speaking-import":
        let f = try CLIFlags.parse(args: args, subcommand: "speaking-import", valueFlags: ["db", "input-file"])
        let data = try readInputData(file: f.str("input-file"))
        var draft = try cliJSONDecoder.decode(CapturedSpeakingDraft.self, from: data)
        let qItems = try JSONInput.parse(data).decodeArray(WithAudio<CapturedSpeakingQuestionDraft>.self, forKey: "questions")
        for w in qItems { try validateOptionalAudioPaths([w.audio.questionAudioSourceFile, w.audio.userAudioSourceFile]) }
        let db = try DatabaseManager(path: f.str("db"))
        var ingested: [String] = []
        draft.questions = try qItems.map { w in
            var q = w.item
            try applyAudio(w.audio.questionAudioSourceFile, remote: q.questionAudioUrl, store: db.attachmentStore,
                           dur: &q.questionAudioDurationSec, ingested: &ingested) { q.questionAudioLocalPath = $0 }
            try applyAudio(w.audio.userAudioSourceFile, remote: q.userAudioUrl, store: db.attachmentStore,
                           dur: &q.userAudioDurationSec, ingested: &ingested) { q.userAudioLocalPath = $0 }
            return q
        }
        let sid = try db.saveSpeakingCapture(draft)
        let turns = try db.fetchSpeakingTurns(sessionId: sid)
        try writeObj([
            "id": j(sid), "mode": "speaking", "turn_count": j(turns.count),
            "recorded_turn_count": j(turns.filter(\.hasUserAudio).count), "ingested_audio_paths": j(ingested),
        ])

    case "resolve-plan-target":
        let f = try CLIFlags.parse(args: args, subcommand: "resolve-plan-target", valueFlags: ["db", "target"])
        let inp = f.str("target") == nil ? try JSONInput.fromStdin() : nil
        let rawTarget = try f.str("target") ?? (try inp?.reqStr("target") ?? "")
        let dbPath = f.str("db") ?? inp?.str("db")
        let kind: String
        let jumpable: Bool
        var review: JSONVal = nil
        var practice: JSONVal = nil
        switch KoolearnWebController.parsePlanTaskTarget(rawTarget) {
        case .none:
            kind = "none"
            jumpable = false
        case .clips:
            kind = "clips"
            jumpable = true
        case .practice(let p):
            kind = "practice"
            jumpable = true
            practice = [
                "skill": jo(p.skill?.rawValue), "entry": j(p.entry.rawValue),
                "path": j(KoolearnWebController.resolvedPracticePath(for: p)),
                "book": jo(p.book), "test": jo(p.test), "task": jo(p.task),
            ]
        case .review(let r):
            let res = try DatabaseManager(path: dbPath).resolvePlanReviewTarget(r)
            kind = "review"
            jumpable = true
            review = [
                "skill": j(res.skill.rawValue), "record_id": jo(res.recordId), "preferred_part": jo(res.preferredPart),
                "error_filter": jo(res.errorFilter), "clears_error_filter": j(res.clearsErrorFilter),
                "matched_by": j(res.matchedBy), "found": j(res.found),
            ]
        }
        try writeObj(["raw_target": j(rawTarget), "kind": j(kind), "is_jumpable": j(jumpable), "review": review, "practice": practice])

    case "review-switcher-inspect":
        let f = try CLIFlags.parse(args: args, subcommand: "review-switcher-inspect", valueFlags: ["db", "segment", "selected-id"])
        let seg = trim(f.str("segment") ?? "reading").lowercased()
        let selId = try f.int64("selected-id")
        let db = try DatabaseManager(path: f.str("db"))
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
            let chosen = pick(logs, idOf: \.id, title: \.testName)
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
        let f = try CLIFlags.parse(args: args, subcommand: "obs-audit", valueFlags: ["db", "limit", "since"])
        try writeJSON(try DatabaseManager(path: f.str("db")).fetchCaptureAuditReport(
            limit: try f.int("limit", min: 1) ?? 100, sinceTS: f.str("since")
        ))

    case "obs-summary":
        let f = try CLIFlags.parse(args: args, subcommand: "obs-summary", valueFlags: ["db", "since", "top"])
        try writeJSON(try DatabaseManager(path: f.str("db")).fetchObservabilitySummary(
            sinceTS: f.str("since"), topLimit: try f.int("top", min: 1) ?? 10
        ))

    case "obs-perf":
        let f = try CLIFlags.parse(args: args, subcommand: "obs-perf", valueFlags: ["db", "since", "kind"], boolFlags: ["live-sample"])
        let live = f.flag("live-sample") ? RuntimePerfSampler.shared.sample(checkpoint: "cli_live_sample") : nil
        try writeJSON(try DatabaseManager(path: f.str("db")).fetchPerfReport(
            sinceTS: f.str("since"), sampleKind: f.str("kind"), liveSample: live
        ))

    case "obs-record-batch":
        try handleObsRecordBatch(args: args)

    case "obs-audit-draft":
        let inp = try JSONInput.fromStdin()
        let rawMode = try inp.reqStr("mode")
        let draft: CaptureDraft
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
            let ttRaw = trim(inp.str("task_type") ?? "task1").lowercased()
            let tt = try parseEnum(ttRaw, WritingTaskType.init(rawValue:), label: "writing task_type")
            draft = .writing(.init(
                taskType: tt, testName: inp.str("test_name") ?? "Audit Writing", promptText: inp.str("prompt_text") ?? "",
                essayText: inp.str("essay_text") ?? "", wordCount: inp.int("word_count") ?? 0,
                imageUrl: inp.str("image_url") ?? "", imagePath: inp.str("image_path") ?? "",
                extraImageUrls: inp.strings("extra_image_urls"), extraImagePaths: inp.strings("extra_image_paths")
            ))
        case "speaking":
            draft = .speaking(.init(
                sourceSite: "web", topicTitle: inp.str("topic_title") ?? inp.str("test_name") ?? "Audit Speaking",
                partScope: inp.str("part_scope") ?? "", practicedDate: inp.str("practiced_date") ?? DateFormatting.todayISODate(),
                durationMin: inp.int("duration_min"),
                questions: try inp.decodeArray(CapturedSpeakingQuestionDraft.self, forKey: "questions"),
                captureFingerprint: "", sourceUrl: inp.str("source_url") ?? ""
            ))
        case "snapshot":
            let status = RawCaptureStatus(rawValue: trim(inp.str("status") ?? "pending").lowercased()) ?? .pending
            draft = .snapshot(.init(
                sourceUrl: inp.str("source_url") ?? "https://ielts.koolearn.com/test",
                pageTitle: inp.str("page_title") ?? "", skillHint: inp.str("skill_hint") ?? "unknown",
                payloadJson: inp.str("payload_json") ?? "{}", status: status
            ))
        default:
            throw CLIError.invalidArgument("Unsupported obs-audit-draft mode '\(rawMode)'")
        }
        try writeJSON(CaptureQualityAuditor.audit(
            draft: draft, richnessBefore: inp.int("richness_before"),
            failedMediaDownloads: inp.int("failed_media_downloads") ?? 0,
            checkLocalMediaCache: inp.bool("check_local_media_cache") ?? true
        ))

    case "obs-prune-raw-captures":
        let f = try CLIFlags.parse(
            args: args, subcommand: "obs-prune-raw-captures", valueFlags: ["db", "older-than-days", "keep-latest-clean"]
        )
        try writeJSON(try DatabaseManager(path: f.str("db")).pruneOldCleanRawCaptures(
            olderThanDays: try f.int("older-than-days", min: 0) ?? 14,
            keepLatestClean: try f.int("keep-latest-clean", min: 0) ?? 20
        ))

    case "bench":
        try writeJSON(try runBenchmarkSubcommand(args: args))

    default:
        throw CLIError.unknownSubcommand(subcommand)
    }
}

do {
    try runCLI()
} catch {
    let msg = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    if var data = try? cliJSONEncoder.encode(["error": msg]) {
        data.append(0x0A)
        try? FileHandle.standardError.write(contentsOf: data)
    } else if let fb = "error: \(msg)\n".data(using: .utf8) {
        try? FileHandle.standardError.write(contentsOf: fb)
    }
    exit(1)
}
