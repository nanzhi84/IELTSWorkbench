import Darwin
import Foundation
import os

internal final class UnfairLock: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<os_unfair_lock_s>

    init() {
        storage = .allocate(capacity: 1)
        storage.initialize(to: os_unfair_lock_s())
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(storage)
        defer { os_unfair_lock_unlock(storage) }
        return try body()
    }
}

public enum Skill: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case listening, reading, writing, speaking
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .listening: return "听力"
        case .reading: return "阅读"
        case .writing: return "写作"
        case .speaking: return "口语"
        }
    }
}

public protocol CodedErrorLabel: RawRepresentable where RawValue == String {
    var displayName: String { get }
    var shortName: String { get }
}

public extension CodedErrorLabel {
    static func displayName(for code: String) -> String { Self(rawValue: code)?.displayName ?? code }
    static func shortName(for code: String) -> String { Self(rawValue: code)?.shortName ?? code }
}

public enum ListeningErrorType: String, Codable, CaseIterable, Identifiable, Hashable, Sendable, CodedErrorLabel {
    case missedBlank = "missed_blank"
    case lostTrack = "lost_track"
    case spellingForm = "spelling_form"
    case phoneticConfusion = "phonetic_confusion"
    case distractorTrap = "distractor_trap"
    case paraphraseMiss = "paraphrase_miss"
    case vocabBlocker = "vocab_blocker"
    case guessedLucky = "guessed_lucky"
    case needsReview = "needs_review"

    public var id: String { rawValue }
    public static let standardCases: [ListeningErrorType] = allCases.filter { $0 != .needsReview }

    private var labels: (display: String, short: String) {
        switch self {
        case .missedBlank: return ("单点漏听", "单点漏听")
        case .lostTrack: return ("连环定位崩盘", "连环漏听")
        case .spellingForm: return ("拼写/单复数/数字", "拼写/单复数")
        case .phoneticConfusion: return ("辨音/弱读混淆", "辨音/弱读")
        case .distractorTrap: return ("干扰项/转折上当", "干扰项")
        case .paraphraseMiss: return ("同义替换未识别", "同义替换")
        case .vocabBlocker: return ("核心生词阻塞", "核心生词")
        case .guessedLucky: return ("蒙对隐患", "蒙对隐患")
        case .needsReview: return ("待归因", "待归因")
        }
    }

    public var displayName: String { labels.display }
    public var shortName: String { labels.short }
}

public enum ReadingErrorType: String, Codable, CaseIterable, Identifiable, Hashable, Sendable, CodedErrorLabel {
    case tfngLogic = "tfng_logic"
    case locatorMiss = "locator_miss"
    case paraphraseMiss = "paraphrase_miss"
    case longSentence = "long_sentence"
    case detailTrap = "detail_trap"
    case timeOut = "time_out"
    case guessedLucky = "guessed_lucky"
    case needsReview = "needs_review"

    public var id: String { rawValue }
    public static let standardCases: [ReadingErrorType] = allCases.filter { $0 != .needsReview }

    private var labels: (display: String, short: String) {
        switch self {
        case .tfngLogic: return ("False/NG 边界误判", "TFNG 逻辑")
        case .locatorMiss: return ("定位失败/耗时过长", "定位慢")
        case .paraphraseMiss: return ("同义替换未识别", "同义替换")
        case .longSentence: return ("长难句理解偏差", "长难句")
        case .detailTrap: return ("限定词/偷换概念陷阱", "细节陷阱")
        case .timeOut: return ("超时未做/瞎蒙", "超时未做")
        case .guessedLucky: return ("蒙对隐患", "蒙对隐患")
        case .needsReview: return ("待归因", "待归因")
        }
    }

    public var displayName: String { labels.display }
    public var shortName: String { labels.short }
}

public enum TargetStage: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case stage1 = 1
    case stage2 = 2
    public var id: Int { rawValue }
}

public enum RawCaptureStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case pending, parsed, failed
}

public enum WritingTaskType: String, Codable, CaseIterable, Hashable, Sendable {
    case task1, task2
    public var displayName: String { self == .task1 ? "Task 1" : "Task 2" }
    public var primaryCriterionCode: String { self == .task1 ? "TA" : "TR" }
}

public enum WritingStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case submitted, graded
}

public enum SpeakingStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case recorded, graded

    internal static func parse(_ raw: String) -> SpeakingStatus {
        switch raw.trimmed.lowercased() {
        case "recorded", "pending", "submitted": return .recorded
        default: return .graded
        }
    }

    public init(from decoder: Decoder) throws {
        self = Self.parse((try? decoder.singleValueContainer().decode(String.self)) ?? "")
    }
}

public struct TargetConfig: Codable, Hashable, Sendable {
    public let schemaVersion: String
    public let returnDate: String
    public let stage1Overall: Double
    public let stage1Min: Double
    public let stage2Overall: Double
    public let stage2Min: Double
    public let activeStage: TargetStage

    public init(
        schemaVersion: String = "10.0", returnDate: String = "2027-03-01",
        stage1Overall: Double = 6.5, stage1Min: Double = 6.0,
        stage2Overall: Double = 7.0, stage2Min: Double = 6.5, activeStage: TargetStage = .stage1
    ) {
        self.schemaVersion = schemaVersion
        self.returnDate = returnDate
        self.stage1Overall = stage1Overall
        self.stage1Min = stage1Min
        self.stage2Overall = stage2Overall
        self.stage2Min = stage2Min
        self.activeStage = activeStage
    }

    public init(settingsMap: [String: String]) {
        func band(_ key: String, fallback: Double) -> Double {
            DataDomainUtil.clampedBand(Double((settingsMap[key] ?? "").trimmed)) ?? fallback
        }
        let stageRaw = Int((settingsMap["active_stage"] ?? "").trimmed) ?? 1
        self.init(
            schemaVersion: settingsMap["schema_version"] ?? "10.0",
            returnDate: settingsMap["return_date"] ?? "2027-03-01",
            stage1Overall: band("stage1_overall", fallback: 6.5),
            stage1Min: band("stage1_min", fallback: 6.0),
            stage2Overall: band("stage2_overall", fallback: 7.0),
            stage2Min: band("stage2_min", fallback: 6.5),
            activeStage: TargetStage(rawValue: stageRaw) ?? .stage1
        )
    }

    public var currentMinTarget: Double { activeStage == .stage2 ? stage2Min : stage1Min }

    private func gregorianDaysRemaining(from ref: (year: Int, month: Int, day: Int)) -> Int? {
        guard let t = DateFormatting.parseGregorianISODateYMD(returnDate) else { return nil }
        return max(
            0,
            DateFormatting.civilDaysFromEpoch(year: t.year, month: t.month, day: t.day)
                - DateFormatting.civilDaysFromEpoch(year: ref.year, month: ref.month, day: ref.day)
        )
    }

    internal func countdownDaysLocal(from referenceDate: Date = Date()) -> Int? {
        DateFormatting.localYMD(for: referenceDate).flatMap(gregorianDaysRemaining(from:))
            ?? countdownDays(from: referenceDate)
    }

    public func countdownDays(from referenceDate: Date = Date(), calendar: Calendar = .current) -> Int? {
        if calendar.identifier == .gregorian {
            if calendar.timeZone == TimeZone.current, let fast = DateFormatting.localYMD(for: referenceDate) {
                return gregorianDaysRemaining(from: fast)
            }
            let c = calendar.dateComponents([.year, .month, .day], from: referenceDate)
            return c.year.flatMap { y in c.month.flatMap { m in c.day.flatMap { gregorianDaysRemaining(from: (y, m, $0)) } } }
        }
        guard let target = DateFormatting.parseISODate(returnDate, calendar: calendar) else { return nil }
        let start = calendar.startOfDay(for: referenceDate)
        return max(0, calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: target)).day ?? 0)
    }
}

internal enum LenientJSON {
    static let decoder = JSONDecoder()

    static let sortedEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static func decodeLossyArray<T: Decodable>(_ type: T.Type, from json: String) -> [T] {
        let trimmed = json.trimmed
        guard !trimmed.isEmpty, trimmed != "[]", let data = trimmed.data(using: .utf8) else { return [] }
        return (try? decoder.decode(LossyArray<T>.self, from: data))?.elements ?? []
    }

    static func encodeJSON<T: Encodable>(_ value: T, fallback: String) -> String {
        (try? sortedEncoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? fallback
    }

    static func encodeArray<T: Encodable>(_ items: [T]) -> String {
        items.isEmpty ? "[]" : encodeJSON(items, fallback: "[]")
    }

    static func dedupTrimmedStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.compactMap { raw -> String? in
            let t = raw.trimmed
            return (!t.isEmpty && seen.insert(t).inserted) ? t : nil
        }
    }

    private struct AnyDecodable: Decodable {
        init(from decoder: Decoder) throws {
            if let s = try? decoder.singleValueContainer(),
               s.decodeNil() || (try? s.decode(Bool.self)) != nil || (try? s.decode(Int64.self)) != nil
                || (try? s.decode(Double.self)) != nil || (try? s.decode(String.self)) != nil { return }
            if var u = try? decoder.unkeyedContainer() {
                while !u.isAtEnd {
                    let prev = u.currentIndex
                    _ = try? u.decode(AnyDecodable.self)
                    if u.currentIndex == prev { break }
                }
            } else if let k = try? decoder.container(keyedBy: DynamicKey.self) {
                for key in k.allKeys { _ = try? k.decode(AnyDecodable.self, forKey: key) }
            }
        }
    }

    struct LossyArray<Element: Decodable>: Decodable {
        let elements: [Element]
        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var decoded: [Element] = []
            while !container.isAtEnd {
                let prev = container.currentIndex
                if let element = try? container.decode(Element.self) { decoded.append(element) }
                else { _ = try? container.decode(AnyDecodable.self) }
                if container.currentIndex == prev { break }
            }
            self.elements = decoded
        }
    }

    internal struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init(_ key: String) {
            self.stringValue = key
            self.intValue = nil
        }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    struct LossyIntDict: Decodable {
        let values: [String: Int]
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: DynamicKey.self)
            var out: [String: Int] = [:]
            for k in c.allKeys { if let v = c.decInt(k) { out[k.stringValue] = v } }
            self.values = out
        }
    }
}

internal extension KeyedDecodingContainer {
    func decDbl(_ key: K) -> Double? {
        if let v = try? decodeIfPresent(Double.self, forKey: key) { return v.isFinite ? v : nil }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return Double(v) }
        if let raw = try? decodeIfPresent(String.self, forKey: key), let v = Double(raw.trimmed), v.isFinite { return v }
        return nil
    }

    func decInt(_ key: K) -> Int? {
        func rounded(_ d: Double) -> Int? {
            (d.isFinite && d >= Double(Int.min) && d <= Double(Int.max)) ? Int(d.rounded()) : nil
        }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return rounded(d) }
        if let raw = try? decodeIfPresent(String.self, forKey: key) {
            let t = raw.trimmed
            return Int(t) ?? Double(t).flatMap(rounded)
        }
        return nil
    }

    func decBool(_ key: K) -> Bool? {
        if let v = try? decodeIfPresent(Bool.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v != 0 }
        if let raw = try? decodeIfPresent(String.self, forKey: key) {
            switch raw.trimmed.lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    @inline(__always) func decStr(_ key: K, _ fallback: String = "") -> String {
        (try? decodeIfPresent(String.self, forKey: key)) ?? fallback
    }
    @inline(__always) func decOptStr(_ key: K) -> String? { try? decodeIfPresent(String.self, forKey: key) }

    func decLossy<T: Decodable>(_ type: T.Type, _ key: K) -> [T] {
        (try? decodeIfPresent(LenientJSON.LossyArray<T>.self, forKey: key))?.elements ?? []
    }

    func decTrimmedStrings(_ key: K) -> [String] {
        decLossy(String.self, key).map(\.trimmed).filter { !$0.isEmpty }
    }

    func decTrimmedStringsOrNil(_ key: K) -> [String]? {
        guard contains(key) else { return nil }
        let values = decTrimmedStrings(key)
        return values.isEmpty ? nil : values
    }

    func decLossyFallback<T: Decodable, L: CodingKey>(_ type: T.Type, _ key: K, _ decoder: Decoder, fallback: L) -> [T] {
        let primary = decLossy(type, key)
        return !primary.isEmpty ? primary : ((try? decoder.container(keyedBy: L.self))?.decLossy(type, fallback) ?? [])
    }

    @inline(__always) func req<T: Decodable>(_ key: K) throws -> T { try decode(T.self, forKey: key) }
    @inline(__always) func opt<T: Decodable>(_ key: K) throws -> T? { try decodeIfPresent(T.self, forKey: key) }
    @inline(__always) func def<T: Decodable>(_ key: K, _ fallback: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? fallback }
}

internal extension KeyedEncodingContainer {
    mutating func encOrNil<T: Encodable>(_ value: T?, forKey key: K) throws {
        if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
    }
}

fileprivate extension KeyedEncodingContainer where K == LenientJSON.DynamicKey {
    mutating func put<T: Encodable>(_ key: String, _ value: T) throws { try encode(value, forKey: .init(key)) }
    mutating func putNil<T: Encodable>(_ key: String, _ value: T?) throws { try encOrNil(value, forKey: .init(key)) }
}

public struct ContentBlock: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let text: String
    public let speaker: String?
    public let startSec: Double?
    public let endSec: Double?

    public init(id: String, label: String = "", text: String, speaker: String? = nil, startSec: Double? = nil, endSec: Double? = nil) {
        self.id = id
        self.label = label
        self.text = text
        self.speaker = speaker
        self.startSec = startSec.flatMap { $0.isFinite ? $0 : nil }
        self.endSec = endSec.flatMap { $0.isFinite ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, text, speaker
        case startSec = "start_sec"
        case endSec = "end_sec"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: c.decStr(.id), label: c.decStr(.label), text: c.decStr(.text),
            speaker: c.decOptStr(.speaker), startSec: c.decDbl(.startSec), endSec: c.decDbl(.endSec)
        )
    }
}

public struct QuestionOption: Codable, Identifiable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let text: String

    public init(key: String, text: String) {
        self.key = key
        self.text = text
    }

    private enum CodingKeys: String, CodingKey { case key, text }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(key: c.decStr(.key), text: c.decStr(.text))
    }
}

public struct QuestionGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { groupIndex }
    public let groupIndex: Int
    public let qStart: Int
    public let qEnd: Int
    public let questionType: String
    public let instruction: String
    public let sharedStem: String
    public let options: [QuestionOption]
    public let allowReuse: Bool
    public var imageUrls: [String]?
    public var imageLocalPaths: [String]?

    public init(
        groupIndex: Int, qStart: Int, qEnd: Int, questionType: String = "",
        instruction: String = "", sharedStem: String = "", options: [QuestionOption] = [],
        allowReuse: Bool = false, imageUrls: [String]? = nil, imageLocalPaths: [String]? = nil
    ) {
        self.groupIndex = groupIndex
        self.qStart = qStart
        self.qEnd = qEnd
        self.questionType = questionType
        self.instruction = instruction
        self.sharedStem = sharedStem
        self.options = options
        self.allowReuse = allowReuse
        self.imageUrls = imageUrls
        self.imageLocalPaths = imageLocalPaths
    }

    private enum CodingKeys: String, CodingKey {
        case instruction, options
        case groupIndex = "group_index"
        case qStart = "q_start"
        case qEnd = "q_end"
        case questionType = "question_type"
        case sharedStem = "shared_stem"
        case allowReuse = "allow_reuse"
        case imageUrls = "image_urls"
        case imageLocalPaths = "image_local_paths"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            groupIndex: c.decInt(.groupIndex) ?? 0, qStart: c.decInt(.qStart) ?? 0, qEnd: c.decInt(.qEnd) ?? 0,
            questionType: c.decStr(.questionType), instruction: c.decStr(.instruction), sharedStem: c.decStr(.sharedStem),
            options: c.decLossy(QuestionOption.self, .options), allowReuse: c.decBool(.allowReuse) ?? false,
            imageUrls: c.decTrimmedStringsOrNil(.imageUrls), imageLocalPaths: c.decTrimmedStringsOrNil(.imageLocalPaths)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(groupIndex, forKey: .groupIndex)
        try c.encode(qStart, forKey: .qStart)
        try c.encode(qEnd, forKey: .qEnd)
        try c.encode(questionType, forKey: .questionType)
        try c.encode(instruction, forKey: .instruction)
        try c.encode(sharedStem, forKey: .sharedStem)
        try c.encode(options, forKey: .options)
        if allowReuse { try c.encode(true, forKey: .allowReuse) }
        try c.encodeIfPresent(imageUrls, forKey: .imageUrls)
        try c.encodeIfPresent(imageLocalPaths, forKey: .imageLocalPaths)
    }
}

public struct ParaphrasePair: Codable, Hashable, Sendable {
    public let question: String
    public let source: String

    public init(question: String, source: String) {
        self.question = question
        self.source = source
    }

    private enum CodingKeys: String, CodingKey { case question, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(question: try c.def(.question, ""), source: try c.def(.source, ""))
    }
}

public struct EvidenceAnchor: Codable, Hashable, Sendable {
    public var version: Int = 1
    public var blockId: String = ""
    public var blockLabel: String = ""
    public var evidenceQuote: String = ""
    public var secondaryQuotes: [String] = []
    public var paraphrasePairs: [ParaphrasePair] = []
    public var audioStartSec: Double? = nil
    public var audioEndSec: Double? = nil

    public var isEmpty: Bool {
        blockId.trimmed.isEmpty && blockLabel.trimmed.isEmpty && evidenceQuote.trimmed.isEmpty
            && secondaryQuotes.isEmpty && paraphrasePairs.isEmpty && audioStartSec == nil && audioEndSec == nil
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case blockId = "block_id"
        case blockLabel = "block_label"
        case evidenceQuote = "evidence_quote"
        case secondaryQuotes = "secondary_quotes"
        case paraphrasePairs = "paraphrase_pairs"
        case audioStartSec = "audio_start_sec"
        case audioEndSec = "audio_end_sec"
    }

    public static func decode(from json: String) -> EvidenceAnchor? {
        DataDomainUtil.decodeNonEmptyPayload(EvidenceAnchor.self, from: json, isValid: { !$0.isEmpty })
    }
}

extension EvidenceAnchor {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            version: c.decInt(.version) ?? 1,
            blockId: c.decStr(.blockId), blockLabel: c.decStr(.blockLabel), evidenceQuote: c.decStr(.evidenceQuote),
            secondaryQuotes: c.decLossy(String.self, .secondaryQuotes),
            paraphrasePairs: c.decLossy(ParaphrasePair.self, .paraphrasePairs),
            audioStartSec: c.decDbl(.audioStartSec), audioEndSec: c.decDbl(.audioEndSec)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(blockId, forKey: .blockId)
        try c.encode(blockLabel, forKey: .blockLabel)
        try c.encode(evidenceQuote, forKey: .evidenceQuote)
        try c.encode(secondaryQuotes, forKey: .secondaryQuotes)
        try c.encode(paraphrasePairs, forKey: .paraphrasePairs)
        try c.encodeIfPresent(audioStartSec, forKey: .audioStartSec)
    }
}

public struct PracticeMaterial: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let logId: Int64
    public let part: Int
    public let title: String
    public let contentBlocks: [ContentBlock]
    public let questionGroups: [QuestionGroup]
    public let audioUrl: String
    public let audioLocalPath: String
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: Int64, logId: Int64, part: Int, title: String = "",
        contentBlocks: [ContentBlock] = [], questionGroups: [QuestionGroup] = [],
        audioUrl: String = "", audioLocalPath: String = "",
        createdAt: String = "", updatedAt: String = ""
    ) {
        self.id = id
        self.logId = logId
        self.part = part
        self.title = title
        self.contentBlocks = contentBlocks
        self.questionGroups = questionGroups
        self.audioUrl = audioUrl
        self.audioLocalPath = audioLocalPath
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var hasContentBlocks: Bool { !contentBlocks.isEmpty }

    internal static func decodeContentBlocks(from json: String) -> [ContentBlock] {
        LenientJSON.decodeLossyArray(ContentBlock.self, from: json)
    }
    internal static func decodeQuestionGroups(from json: String) -> [QuestionGroup] {
        LenientJSON.decodeLossyArray(QuestionGroup.self, from: json)
    }
}

public struct PracticeMaterialDraft: Codable, Hashable, Sendable {
    public var part: Int
    public var title: String
    public var contentBlocks: [ContentBlock]
    public var questionGroups: [QuestionGroup]
    public var audioUrl: String
    public var audioLocalPath: String

    public init(
        part: Int, title: String = "",
        contentBlocks: [ContentBlock] = [], questionGroups: [QuestionGroup] = [],
        audioUrl: String = "", audioLocalPath: String = ""
    ) {
        self.part = part
        self.title = title
        self.contentBlocks = contentBlocks
        self.questionGroups = questionGroups
        self.audioUrl = audioUrl
        self.audioLocalPath = audioLocalPath
    }

    public var contentBlocksJSON: String { LenientJSON.encodeArray(contentBlocks) }
    public var questionGroupsJSON: String { LenientJSON.encodeArray(questionGroups) }

    private enum CodingKeys: String, CodingKey {
        case part, title
        case contentBlocks = "content_blocks"
        case questionGroups = "question_groups"
        case audioUrl = "audio_url"
        case audioLocalPath = "audio_local_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            part: try c.def(.part, 1), title: try c.def(.title, ""),
            contentBlocks: try c.def(.contentBlocks, []), questionGroups: try c.def(.questionGroups, []),
            audioUrl: try c.def(.audioUrl, ""), audioLocalPath: try c.def(.audioLocalPath, "")
        )
    }
}

public struct PracticeLog: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let practicedDate: String
    public let skill: Skill
    public let testName: String
    public let rawScore: Int?
    public let bandScore: Double?
    public var totalQuestions: Int = 0
    public let partBreakdownJSON: String
    public let notes: String
    public let writingSubmissionId: Int64?
    public let speakingSessionId: Int64?
    public let createdAt: String
    public var captureFingerprint: String = ""
    public var sourceUrl: String = ""

    public var isObjectiveSkill: Bool { skill == .listening || skill == .reading }

    public var isSingleSectionDrill: Bool {
        guard isObjectiveSkill else { return false }
        return totalQuestions > 0 ? totalQuestions < BandCalculator.fullTestMinimumQuestions : bandScore == nil
    }

    public var officialBandScore: Double? {
        guard !isSingleSectionDrill else { return nil }
        if let valid = DataDomainUtil.clampedBand(bandScore) { return valid }
        if isObjectiveSkill, let rawScore, rawScore >= 0, rawScore <= totalQuestions,
           totalQuestions >= BandCalculator.fullTestMinimumQuestions
        {
            return try? BandCalculator.fullTestBandScore(skill: skill, rawScore: rawScore, totalQuestions: totalQuestions)
        }
        return nil
    }

    public var rawScoreSummary: String? {
        guard let rawScore, totalQuestions > 0 else { return nil }
        let safeRaw = max(0, rawScore)
        let denom = max(totalQuestions, safeRaw)
        let pct = Int((Double(safeRaw) / Double(denom) * 100.0).rounded())
        return "\(safeRaw)/\(denom) (\(pct)%)"
    }

    public var partBreakdown: [String: Int] {
        Self.parseFastFlatIntMap(partBreakdownJSON)
            ?? DataDomainUtil.decodeNonEmptyPayload(LenientJSON.LossyIntDict.self, from: partBreakdownJSON) { _ in true }?.values
            ?? [:]
    }

    private static func parseFastFlatIntMap(_ json: String) -> [String: Int]? {
        var copy = json
        return copy.withUTF8 { buf -> [String: Int]? in
            let n = buf.count
            var i = 0
            @inline(__always) func skipWS() { while i < n && DataDomainUtil.isASCIIWhitespace(buf[i]) { i += 1 } }
            @inline(__always) func atEndAfterBrace() -> Bool {
                i += 1
                skipWS()
                return i == n
            }
            skipWS()
            if i == n { return [:] }
            guard buf[i] == 123 else { return nil }
            i += 1
            skipWS()
            if i < n && buf[i] == 125 { return atEndAfterBrace() ? [:] : nil }
            var result: [String: Int] = [:]
            result.reserveCapacity(4)
            while i < n {
                skipWS()
                guard i < n && buf[i] == 34 else { return nil }
                i += 1
                let ks = i
                while i < n && buf[i] != 34 {
                    if buf[i] == 92 { return nil }
                    i += 1
                }
                guard i < n else { return nil }
                let key = String(decoding: UnsafeBufferPointer(rebasing: buf[ks..<i]), as: UTF8.self)
                i += 1
                skipWS()
                guard i < n && buf[i] == 58 else { return nil }
                i += 1
                skipWS()
                guard i < n else { return nil }
                let neg = buf[i] == 45
                if neg { i += 1 }
                let ns = i
                var val = 0
                while i < n && buf[i] >= 48 && buf[i] <= 57 {
                    let (m, o1) = val.multipliedReportingOverflow(by: 10)
                    let (s, o2) = m.addingReportingOverflow(Int(buf[i] - 48))
                    if o1 || o2 { return nil }
                    val = s
                    i += 1
                }
                guard i > ns, i == n || (buf[i] != 46 && buf[i] != 101 && buf[i] != 69) else { return nil }
                result[key] = neg ? -val : val
                skipWS()
                guard i < n else { return nil }
                if buf[i] == 44 { i += 1 } else if buf[i] == 125 { return atEndAfterBrace() ? result : nil } else { return nil }
            }
            return nil
        }
    }
}

public struct QuestionItem: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let logId: Int64
    public let qNum: Int
    public let part: Int
    public let questionType: String
    public let questionText: String
    public let userAnswer: String
    public let correctAnswer: String
    public let isCorrect: Bool
    public let isGuessed: Bool
    public let autoErrorType: String
    public let agyErrorType: String
    public let agyDiagnosis: String
    public let groupIndex: Int?
    public let optionsJson: String
    public let officialExplanation: String
    public let evidenceAnchorJson: String
    public let createdAt: String

    public init(
        id: Int64, logId: Int64, qNum: Int, part: Int, questionType: String, questionText: String,
        userAnswer: String, correctAnswer: String, isCorrect: Bool, isGuessed: Bool,
        autoErrorType: String, agyErrorType: String, agyDiagnosis: String,
        createdAt: String, groupIndex: Int? = nil, optionsJson: String = "[]",
        officialExplanation: String = "", evidenceAnchorJson: String = "{}"
    ) {
        self.id = id
        self.logId = logId
        self.qNum = qNum
        self.part = part
        self.questionType = questionType
        self.questionText = questionText
        self.userAnswer = userAnswer
        self.correctAnswer = correctAnswer
        self.isCorrect = isCorrect
        self.isGuessed = isGuessed
        self.autoErrorType = autoErrorType
        self.agyErrorType = agyErrorType
        self.agyDiagnosis = agyDiagnosis
        self.groupIndex = groupIndex
        self.optionsJson = optionsJson
        self.officialExplanation = officialExplanation
        self.evidenceAnchorJson = evidenceAnchorJson
        self.createdAt = createdAt
    }

    public var decodedOptions: [QuestionOption] { LenientJSON.decodeLossyArray(QuestionOption.self, from: optionsJson) }
    public var decodedEvidenceAnchor: EvidenceAnchor? { EvidenceAnchor.decode(from: evidenceAnchorJson) }

    public var effectiveOfficialExplanation: String { officialExplanation.trimmed }

    public var effectiveErrorType: String {
        DataDomainUtil.nonEmpty(agyErrorType)
            ?? DataDomainUtil.nonEmpty(autoErrorType)
            ?? (isGuessed ? ListeningErrorType.guessedLucky.rawValue : (isCorrect ? "" : ListeningErrorType.needsReview.rawValue))
    }
}

public struct RawCapture: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let sourceUrl: String
    public let pageTitle: String
    public let skillHint: String
    public let payloadJson: String
    public let status: RawCaptureStatus
    public let linkedLogId: Int64?
    public let createdAt: String
}

public struct WritingSubmission: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let taskType: WritingTaskType
    public let testName: String
    public let rawStoredTestName: String
    public let promptText: String
    public let imagePath: String
    public let extraImagePaths: [String]
    public let essayText: String
    public let wordCount: Int
    public let durationSec: Int
    public let status: WritingStatus
    public let bandOverall: Double?
    public let trScore: Double?
    public let ccScore: Double?
    public let lrScore: Double?
    public let graScore: Double?
    public let feedbackMd: String
    public let reviewJSON: String
    public let createdAt: String
    public let gradedAt: String?
    public let captureFingerprint: String
    public let sourceUrl: String

    public init(
        id: Int64, taskType: WritingTaskType, testName: String, rawStoredTestName: String? = nil,
        promptText: String, imagePath: String, essayText: String, wordCount: Int, durationSec: Int,
        status: WritingStatus, bandOverall: Double?, trScore: Double?, ccScore: Double?, lrScore: Double?,
        graScore: Double?, feedbackMd: String, createdAt: String, gradedAt: String?,
        captureFingerprint: String = "", sourceUrl: String = "", extraImagePaths: [String] = [], reviewJSON: String = "{}"
    ) {
        self.id = id
        self.taskType = taskType
        self.testName = testName
        self.rawStoredTestName = rawStoredTestName ?? testName
        self.promptText = promptText
        self.imagePath = imagePath
        self.extraImagePaths = extraImagePaths
        self.essayText = essayText
        self.wordCount = wordCount
        self.durationSec = durationSec
        self.status = status
        self.bandOverall = bandOverall
        self.trScore = trScore
        self.ccScore = ccScore
        self.lrScore = lrScore
        self.graScore = graScore
        self.feedbackMd = feedbackMd
        self.reviewJSON = reviewJSON
        self.createdAt = createdAt
        self.gradedAt = gradedAt
        self.captureFingerprint = captureFingerprint
        self.sourceUrl = sourceUrl
    }

    public var decodedReview: WritingReviewPayload? { WritingReviewPayload.decode(from: reviewJSON) }
    public var allImagePaths: [String] { LenientJSON.dedupTrimmedStrings([imagePath] + extraImagePaths) }
    public var effectiveReview: WritingReviewPayload? {
        decodedReview ?? (status == .graded ? WritingReviewPayload.fallback(from: self) : nil)
    }

    internal static func decodeExtraImagePaths(from json: String) -> [String] {
        guard !json.isEmpty && json != "[]" else { return [] }
        return LenientJSON.dedupTrimmedStrings(LenientJSON.decodeLossyArray(String.self, from: json))
    }

    internal static func encodeExtraImagePaths(_ paths: [String]) -> String {
        LenientJSON.encodeArray(LenientJSON.dedupTrimmedStrings(paths))
    }
}

public struct SpeakingSession: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let practicedDate: String
    public let topicTitle: String
    public var partScope: String = ""
    public var status: SpeakingStatus = .graded
    public var bandOverall: Double? = nil
    public var fcScore: Double? = nil
    public var lrScore: Double? = nil
    public var graScore: Double? = nil
    public var pScore: Double? = nil
    public var summaryMd: String = ""
    public var reviewJSON: String = "{}"
    public var captureFingerprint: String = ""
    public var sourceUrl: String = ""
    public var gradedAt: String? = nil
    public let createdAt: String
    public let updatedAt: String

    public var isGraded: Bool { status == .graded }
    public var decodedReview: SpeakingSessionReviewPayload? { SpeakingSessionReviewPayload.decode(from: reviewJSON) }
}

public struct SpeakingTurn: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let sessionId: Int64
    public let part: Int
    public let turnOrder: Int
    public var sourceQuestionKey: String = ""
    public let examinerQuestion: String
    public var questionAudioUrl: String = ""
    public var questionAudioLocalPath: String = ""
    public var questionAudioDurationSec: Double? = nil
    public var userAudioUrl: String = ""
    public var userAudioLocalPath: String = ""
    public var userAudioDurationSec: Double? = nil
    public var userTranscript: String = ""
    public var turnFeedback: String = ""
    public var analysisJSON: String = "{}"
    public var modelAnswerText: String = ""
    public var modelAnswerAudioLocalPath: String = ""
    public var modelAnswerAudioDurationSec: Double? = nil
    public let createdAt: String
    public let updatedAt: String

    public var decodedAnalysis: SpeakingTurnAnalysisPayload? { SpeakingTurnAnalysisPayload.decode(from: analysisJSON) }
    public var effectiveAnalysis: SpeakingTurnAnalysisPayload? { decodedAnalysis ?? SpeakingTurnAnalysisPayload.fallback(from: self) }
    public var hasQuestionAudio: Bool { !questionAudioLocalPath.trimmed.isEmpty || !questionAudioUrl.trimmed.isEmpty }
    public var hasUserAudio: Bool { !userAudioLocalPath.trimmed.isEmpty || !userAudioUrl.trimmed.isEmpty }
    public var needsAgyReview: Bool {
        hasUserAudio && userTranscript.trimmed.isEmpty && decodedAnalysis == nil && turnFeedback.trimmed.isEmpty
    }
    public var normalizedMergeKey: String { DataDomainUtil.nonEmpty(sourceQuestionKey) ?? "p\(part)#\(turnOrder)" }
    internal var audioStamp: PersistedSpeakingTurnStamp {
        PersistedSpeakingTurnStamp(
            userAudioUrl: userAudioUrl.trimmed, userAudioLocalPath: userAudioLocalPath.trimmed,
            questionAudioUrl: questionAudioUrl.trimmed, questionAudioLocalPath: questionAudioLocalPath.trimmed
        )
    }
}

public enum StudyClipPriority: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case unrated = 0
    case low = 1
    case medium = 2
    case high = 3
    public var id: Int { rawValue }

    private var meta: (rank: Int, short: String, display: String, desc: String, code: String) {
        switch self {
        case .high: return (3, "高", "高频必背", "跨科高频核心实词、核心同义替换、易混功能词", "high")
        case .medium: return (2, "中", "中频常考", "常见雅思场景词、实用搭配、写作口语提分表达", "medium")
        case .low: return (0, "低", "低频背景", "冷门学科专词或仅需考场跳过的背景词", "low")
        case .unrated: return (1, "待标", "待标权重", "新划词尚未标注权重，巩固时优先于低频词", "unrated")
        }
    }

    public var consolidationRank: Int { meta.rank }
    public var shortLabel: String { meta.short }
    public var displayName: String { meta.display }
    public var descriptionText: String { meta.desc }
    public var code: String { meta.code }

    public static func parse(_ raw: String) -> StudyClipPriority? {
        switch raw.trimmed.lowercased() {
        case "0", "unrated", "待标", "待标权重": return .unrated
        case "1", "low", "低", "低频", "低频背景": return .low
        case "2", "medium", "med", "mid", "中", "中频", "中频常考": return .medium
        case "3", "high", "高", "高频", "高频必背": return .high
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let p = (try? c.decode(Int.self)).flatMap(Self.init(rawValue:))
            ?? (try? c.decode(String.self)).flatMap(Self.parse)
        {
            self = p
            return
        }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "Invalid StudyClipPriority value; expected 0..3 or unrated|low|medium|high."
        )
    }
}

public enum ClipPriorityFilter: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case all, high, medium, low, unrated
    public var id: String { rawValue }
    public var displayName: String { priorityValue?.shortLabel ?? "全部权重" }
    public var priorityValue: StudyClipPriority? { StudyClipPriority.parse(rawValue) }
    public func matches(_ priority: StudyClipPriority) -> Bool { priorityValue.map { $0 == priority } ?? true }

    public static func parse(_ raw: String) -> ClipPriorityFilter? {
        let norm = raw.trimmed.lowercased()
        if norm == "all" || norm == "全部" || norm == "全部权重" { return .all }
        return StudyClipPriority.parse(norm).flatMap { ClipPriorityFilter(rawValue: $0.code) }
    }
}

public enum ClipSortOrder: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case priorityFirst = "priority_first"
    case recentFirst = "recent_first"
    public var id: String { rawValue }
    public var displayName: String { self == .priorityFirst ? "权重优先" : "最新添加" }

    public func areInIncreasingOrder(_ lhs: StudyClip, _ rhs: StudyClip) -> Bool {
        if self == .priorityFirst, lhs.priority.consolidationRank != rhs.priority.consolidationRank {
            return lhs.priority.consolidationRank > rhs.priority.consolidationRank
        }
        return lhs.createdAt != rhs.createdAt ? lhs.createdAt > rhs.createdAt : lhs.id > rhs.id
    }

    public static func parse(_ raw: String) -> ClipSortOrder? {
        switch raw.trimmed.lowercased() {
        case "priority_first", "priority", "weight": return .priorityFirst
        case "recent_first", "recent", "date": return .recentFirst
        default: return nil
        }
    }
}

public enum ClipMasteredFilter: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case unmastered, mastered, all
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .unmastered: return "未掌握"
        case .mastered: return "已掌握"
        case .all: return "全部"
        }
    }
}

public struct ResolvedClipDisplay: Codable, Equatable, Hashable, Sendable {
    public let selectedText: String
    public let highlightStart: Int
    public let highlightEnd: Int

    private enum CodingKeys: String, CodingKey {
        case selectedText = "selected_text"
        case highlightStart = "highlight_start"
        case highlightEnd = "highlight_end"
    }
}

public struct StudyClip: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let selectedText: String
    public let contextSentence: String
    public let highlightStart: Int
    public let highlightEnd: Int
    public let note: String
    public let meaning: String
    public var priority: StudyClipPriority
    public let skill: Skill
    public let sourceTest: String
    public let sourceURL: String
    public let isMastered: Bool
    public let masteredAt: String?
    public let recallStreak: Int
    public let lastRecalledAt: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: Int64, selectedText: String, contextSentence: String, highlightStart: Int, highlightEnd: Int,
        note: String, meaning: String = "", priority: StudyClipPriority = .unrated, skill: Skill,
        sourceTest: String, sourceURL: String, isMastered: Bool, masteredAt: String?,
        recallStreak: Int = 0, lastRecalledAt: String? = nil, createdAt: String, updatedAt: String
    ) {
        self.id = id
        self.selectedText = selectedText
        self.contextSentence = contextSentence
        self.highlightStart = highlightStart
        self.highlightEnd = highlightEnd
        self.note = note
        self.meaning = meaning
        self.priority = priority
        self.skill = skill
        self.sourceTest = sourceTest
        self.sourceURL = sourceURL
        self.isMastered = isMastered
        self.masteredAt = masteredAt
        self.recallStreak = recallStreak
        self.lastRecalledAt = lastRecalledAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func withPriority(_ priority: StudyClipPriority) -> StudyClip {
        var copy = self
        copy.priority = priority
        return copy
    }

    public static func resolveHighlightRange(
        selectedText: String, contextSentence: String, start: Int, end: Int
    ) -> (start: Int, end: Int) {
        let trimmed = selectedText.trimmed
        guard !contextSentence.isEmpty, !trimmed.isEmpty else { return (0, 0) }
        return resolveBaseHighlightRange(
            selectedText: selectedText, trimmed: trimmed, contextSentence: contextSentence, chars: nil, start: start, end: end
        )
    }

    private static func resolveBaseHighlightRange(
        selectedText: String, trimmed: String, contextSentence: String, chars: [Character]?, start: Int, end: Int
    ) -> (start: Int, end: Int) {
        resolveASCIIHighlightRangeIfEligible(
            selectedText: selectedText, trimmedSelection: trimmed, contextSentence: contextSentence, start: start, end: end
        ) ?? resolveUnicodeHighlightRange(
            selectedText: selectedText, trimmedSelection: trimmed, contextSentence: contextSentence,
            sentenceChars: chars ?? Array(contextSentence), start: start, end: end
        )
    }

    private static func isPureASCIIWithoutCR(_ text: String) -> Bool { !text.utf8.contains { $0 >= 0x80 || $0 == 13 } }

    private static func resolveASCIIHighlightRangeIfEligible(
        selectedText: String, trimmedSelection: String, contextSentence: String, start: Int, end: Int
    ) -> (start: Int, end: Int)? {
        guard isPureASCIIWithoutCR(contextSentence), isPureASCIIWithoutCR(selectedText) else { return nil }
        var ctx = contextSentence
        var sel = selectedText
        var trim = trimmedSelection
        return ctx.withUTF8 { ctxBuf in
            guard !ctxBuf.isEmpty else { return (0, 0) }
            return sel.withUTF8 { selBuf in
                trim.withUTF8 { trimBuf in
                    @inline(__always) func matches(_ needle: UnsafeBufferPointer<UInt8>, at pos: Int, ci: Bool) -> Bool {
                        if ci {
                            return (0..<needle.count).allSatisfy {
                                DataDomainUtil.lowerASCII(ctxBuf[pos + $0]) == DataDomainUtil.lowerASCII(needle[$0])
                            }
                        }
                        return (0..<needle.count).allSatisfy { ctxBuf[pos + $0] == needle[$0] }
                    }
                    @inline(__always) func find(_ needle: UnsafeBufferPointer<UInt8>, ci: Bool) -> (Int, Int)? {
                        guard !needle.isEmpty, needle.count <= ctxBuf.count else { return nil }
                        let f = ci ? DataDomainUtil.lowerASCII(needle[0]) : needle[0]
                        for i in 0...(ctxBuf.count - needle.count)
                        where (ci ? DataDomainUtil.lowerASCII(ctxBuf[i]) : ctxBuf[i]) == f && matches(needle, at: i, ci: ci) {
                            return (i, i + needle.count)
                        }
                        return nil
                    }
                    let lo = min(start, end)
                    let hi = max(start, end)
                    let len = hi - lo
                    if lo >= 0, hi > lo, hi <= ctxBuf.count,
                       (len == selBuf.count && matches(selBuf, at: lo, ci: false))
                        || (len == trimBuf.count && len != selBuf.count && matches(trimBuf, at: lo, ci: false))
                    {
                        return (lo, hi)
                    }
                    return find(selBuf, ci: false)
                        ?? (trimBuf.count != selBuf.count ? find(trimBuf, ci: false) : nil)
                        ?? find(trimBuf, ci: true) ?? (0, 0)
                }
            }
        }
    }

    private static func resolveUnicodeHighlightRange(
        selectedText: String, trimmedSelection: String, contextSentence: String,
        sentenceChars: [Character], start: Int, end: Int
    ) -> (start: Int, end: Int) {
        let total = sentenceChars.count
        guard total > 0, !trimmedSelection.isEmpty else { return (0, 0) }
        func bounds(_ r: Range<String.Index>) -> (Int, Int) {
            (contextSentence.distance(from: contextSentence.startIndex, to: r.lowerBound),
             contextSentence.distance(from: contextSentence.startIndex, to: r.upperBound))
        }
        let lo = min(start, end)
        let hi = max(start, end)
        if lo >= 0, hi > lo {
            if hi <= total {
                let s = String(sentenceChars[lo..<hi])
                if s == selectedText || s == trimmedSelection { return (lo, hi) }
            }
            if hi <= contextSentence.utf16.count {
                let uS = contextSentence.utf16.index(contextSentence.utf16.startIndex, offsetBy: lo)
                let uE = contextSentence.utf16.index(contextSentence.utf16.startIndex, offsetBy: hi)
                if let cS = uS.samePosition(in: contextSentence), let cE = uE.samePosition(in: contextSentence), cS < cE {
                    let s = String(contextSentence[cS..<cE])
                    if s == selectedText || s == trimmedSelection { return bounds(cS..<cE) }
                }
            }
        }
        let hit = contextSentence.range(of: selectedText)
            ?? (trimmedSelection != selectedText ? contextSentence.range(of: trimmedSelection) : nil)
            ?? contextSentence.range(of: trimmedSelection, options: .caseInsensitive)
        return hit.map(bounds) ?? (0, 0)
    }

    public var resolvedDisplaySelection: ResolvedClipDisplay {
        Self.resolveDisplaySelection(selectedText: selectedText, contextSentence: contextSentence, start: highlightStart, end: highlightEnd)
    }

    public static func resolveDisplaySelection(
        selectedText: String, contextSentence: String, start: Int = 0, end: Int = 0
    ) -> ResolvedClipDisplay {
        let trimmed = selectedText.trimmed
        guard !contextSentence.isEmpty, !trimmed.isEmpty else {
            return ResolvedClipDisplay(selectedText: trimmed, highlightStart: 0, highlightEnd: 0)
        }
        let chars = Array(contextSentence)
        let base = resolveBaseHighlightRange(
            selectedText: selectedText, trimmed: trimmed, contextSentence: contextSentence, chars: chars, start: start, end: end
        )
        guard base.start >= 0, base.end > base.start, base.end <= chars.count else {
            return ResolvedClipDisplay(selectedText: trimmed, highlightStart: 0, highlightEnd: 0)
        }
        let snapped = snapSelectionRange(in: chars, rawStart: base.start, rawEnd: base.end)
        if snapped.start >= 0, snapped.end > snapped.start, snapped.end <= chars.count,
           let text = DataDomainUtil.nonEmpty(String(chars[snapped.start..<snapped.end]))
        {
            return ResolvedClipDisplay(selectedText: text, highlightStart: snapped.start, highlightEnd: snapped.end)
        }
        return ResolvedClipDisplay(selectedText: trimmed, highlightStart: base.start, highlightEnd: base.end)
    }

    private static let singleWordAbbreviations = DataDomainUtil.wordSet("""
        dr mr mrs ms prof st sr jr rev gen gov sen rep capt col lt sgt vs etc fig no vol al approx dept est
        inc ltd co corp jan feb mar apr jun jul aug sep sept oct nov dec min max sec hr tel ext pp
        """)
    private static let multiPeriodAbbrevRegex = DataDomainUtil.rx(#"(?:^|[\s(\["'“‘,/;-])(?:[A-Za-z]{1,2}\.){2,}$"#)
    private static let singleWordAbbrevRegex = DataDomainUtil.rx(#"(?:^|[\s(\["'“‘,/;-])([A-Za-z]{1,8})\.$"#)
    private static let openToClose: [Character: Character] = ["“": "”", "‘": "’", "(": ")", "[": "]"]
    private static let closeToOpen: [Character: Character] = ["”": "“", "’": "‘", ")": "(", "]": "["]

    private static func isWS(_ ch: Character) -> Bool { ch.isWhitespace || ch.isNewline }
    private static func isLatinLetter(_ ch: Character) -> Bool { ch.isASCII && ch.isLetter }
    private static func isEdgePunct(_ ch: Character) -> Bool { ch == "," || ch == ";" || ch == ":" || ch == "–" || ch == "—" || ch == "-" }
    private static func isTrimDelim(_ ch: Character, period: Bool) -> Bool {
        isWS(ch) || isEdgePunct(ch) || ch == "!" || ch == "?" || (period && ch == ".")
    }

    private static func isLatinTokenChar(_ chars: [Character], at idx: Int) -> Bool {
        guard idx >= 0 && idx < chars.count else { return false }
        let ch = chars[idx]
        if isLatinLetter(ch) { return true }
        return (ch == "-" || ch == "'" || ch == "’")
            && idx > 0 && idx + 1 < chars.count && isLatinLetter(chars[idx - 1]) && isLatinLetter(chars[idx + 1])
    }

    private static func isAbbreviationPeriod(_ chars: [Character], dotIndex: Int) -> Bool {
        guard dotIndex > 0, dotIndex < chars.count, chars[dotIndex] == "." else { return false }
        if dotIndex + 1 < chars.count,
           isLatinLetter(chars[dotIndex + 1]) || (chars[dotIndex + 1].isASCII && chars[dotIndex + 1].isNumber) { return true }
        let prefix = String(chars[max(0, dotIndex - 24)...dotIndex])
        if DataDomainUtil.firstMatch(multiPeriodAbbrevRegex, in: prefix) != nil { return true }
        return DataDomainUtil.firstCapture(singleWordAbbrevRegex, in: prefix).map { singleWordAbbreviations.contains($0.lowercased()) }
            ?? false
    }

    private static func snapSelectionRange(in chars: [Character], rawStart: Int, rawEnd: Int) -> (start: Int, end: Int) {
        guard rawStart >= 0, rawEnd > rawStart, rawEnd <= chars.count else { return (rawStart, rawEnd) }
        var start = rawStart
        var end = rawEnd
        func trimWSBounds() {
            while start < end && isWS(chars[start]) { start += 1 }
            while end > start && isWS(chars[end - 1]) { end -= 1 }
        }
        trimWSBounds()
        guard start < end else { return (rawStart, rawEnd) }
        func tokenBounds(around pivot: Int, loLimit: Int, hiLimit: Int) -> (Int, Int) {
            var ts = pivot
            var te = pivot
            while ts > loLimit && isLatinTokenChar(chars, at: ts - 1) { ts -= 1 }
            while te < hiLimit && isLatinTokenChar(chars, at: te) { te += 1 }
            return (ts, te)
        }
        if end < chars.count && isLatinLetter(chars[end - 1]) && isLatinLetter(chars[end]) {
            let (ts, te) = tokenBounds(around: end, loLimit: start, hiLimit: chars.count)
            var before = ts
            while before > start,
                  isTrimDelim(chars[before - 1], period: false)
                    || (chars[before - 1] == "." && !isAbbreviationPeriod(chars, dotIndex: before - 1)) { before -= 1 }
            let inside = end - ts
            end = (before > start && inside <= 2 && inside <= te - end) ? before : te
        }
        if start > 0 && isLatinLetter(chars[start - 1]) && isLatinLetter(chars[start]) {
            let (ts, te) = tokenBounds(around: start, loLimit: 0, hiLimit: end)
            var after = te
            while after < end && isTrimDelim(chars[after], period: true) { after += 1 }
            let inside = te - start
            start = (after < end && inside <= 2 && inside <= start - ts) ? after : ts
        }
        let snapped = (start, end)
        while start < end {
            let prev = (start, end)
            trimWSBounds()
            guard start < end else { break }
            let slice = chars[start..<end]
            let first = chars[start]
            let last = chars[end - 1]
            let pluralPoss = slice.count > 1 && (chars[end - 2] == "s" || chars[end - 2] == "S")
            if isEdgePunct(first) || (openToClose[first].map { !slice.contains($0) } ?? false)
                || ((first == "\"" || first == "'") && !slice.dropFirst().contains(first))
            {
                start += 1
                continue
            }
            let strayDot = last == "." && slice.count > 1 && !slice.contains(where: isWS)
                && chars[end - 2] != "." && !isAbbreviationPeriod(chars, dotIndex: end - 1)
            if isEdgePunct(last) || strayDot
                || (closeToOpen[last].map { !slice.contains($0) && !(last == "’" && pluralPoss) } ?? false)
                || (last == "\"" && !slice.dropLast().contains("\""))
                || (last == "'" && !slice.dropLast().contains("'") && !pluralPoss)
            {
                end -= 1
                continue
            }
            if (start, end) == prev { break }
        }
        return start < end ? (start, end) : (snapped.0 < snapped.1 ? snapped : (rawStart, rawEnd))
    }

    private enum CodingKeys: String, CodingKey {
        case id, note, meaning, priority, skill
        case selectedText = "selected_text"
        case contextSentence = "context_sentence"
        case highlightStart = "highlight_start"
        case highlightEnd = "highlight_end"
        case sourceTest = "source_test"
        case sourceURL = "source_url"
        case isMastered = "is_mastered"
        case masteredAt = "mastered_at"
        case recallStreak = "recall_streak"
        case lastRecalledAt = "last_recalled_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(selectedText, forKey: .selectedText)
        try c.encode(contextSentence, forKey: .contextSentence)
        try c.encode(highlightStart, forKey: .highlightStart)
        try c.encode(highlightEnd, forKey: .highlightEnd)
        try c.encode(note, forKey: .note)
        try c.encode(meaning, forKey: .meaning)
        try c.encode(priority, forKey: .priority)
        try c.encode(skill.rawValue, forKey: .skill)
        try c.encode(sourceTest, forKey: .sourceTest)
        try c.encode(sourceURL, forKey: .sourceURL)
        try c.encode(isMastered, forKey: .isMastered)
        try c.encOrNil(masteredAt, forKey: .masteredAt)
        try c.encode(recallStreak, forKey: .recallStreak)
        try c.encOrNil(lastRecalledAt, forKey: .lastRecalledAt)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

public enum ClipNavigationFilter: Hashable, Sendable {
    case all
    case skill(Skill)
    case source(skill: Skill, sourceTest: String)
    case unclassified(skill: Skill)

    public var skill: Skill? {
        switch self {
        case .all: return nil
        case .skill(let s), .source(let s, _), .unclassified(let s): return s
        }
    }
}

public struct ClipSourceBucket: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(skill.rawValue)::\(isUnclassified ? "__unclassified__" : sourceTest)" }
    public let skill: Skill
    public let sourceTest: String
    public let displayName: String
    public let count: Int
    public let isUnclassified: Bool
    public let latestCreatedAt: String

    public init(
        skill: Skill, sourceTest: String, displayName: String,
        count: Int, isUnclassified: Bool = false, latestCreatedAt: String = ""
    ) {
        self.skill = skill
        self.sourceTest = sourceTest
        self.displayName = displayName
        self.count = count
        self.isUnclassified = isUnclassified
        self.latestCreatedAt = latestCreatedAt
    }

    public var navigationFilter: ClipNavigationFilter {
        isUnclassified ? .unclassified(skill: skill) : .source(skill: skill, sourceTest: sourceTest)
    }

    private enum CodingKeys: String, CodingKey {
        case skill, count
        case sourceTest = "source_test"
        case displayName = "display_name"
        case isUnclassified = "is_unclassified"
        case latestCreatedAt = "latest_created_at"
    }
}

public struct ClipSkillSourceGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: String { skill.rawValue }
    public let skill: Skill
    public let totalCount: Int
    public let sources: [ClipSourceBucket]

    public init(skill: Skill, totalCount: Int, sources: [ClipSourceBucket]) {
        self.skill = skill
        self.totalCount = totalCount
        self.sources = sources
    }

    private enum CodingKeys: String, CodingKey {
        case skill, sources
        case totalCount = "total_count"
    }
}

public struct ClipGroupCount: Codable, Identifiable, Hashable, Sendable {
    public var id: String { sourceTest }
    public let sourceTest: String
    public let count: Int

    private enum CodingKeys: String, CodingKey {
        case sourceTest = "source_test"
        case count
    }
}

public struct ClipUpsertResult: Codable, Hashable, Sendable {
    public let id: Int64
    public let inserted: Bool
    public let clip: StudyClip
}

public struct ClipListResult: Codable, Hashable, Sendable {
    public let clips: [StudyClip]
    public let totalCount: Int
    public let testGroups: [ClipGroupCount]
    public var skillSourceGroups: [ClipSkillSourceGroup] = []

    private enum CodingKeys: String, CodingKey {
        case clips
        case totalCount = "total_count"
        case testGroups = "test_groups"
        case skillSourceGroups = "skill_source_groups"
    }
}

public struct SelectionClipDraft: Codable, Hashable, Sendable {
    public var selectedText: String
    public var contextSentence: String
    public var highlightStart: Int
    public var highlightEnd: Int
    public var note: String
    public var meaning: String
    public var skill: Skill
    public var sourceTest: String
    public var sourceURL: String
    public var anchorX: Double
    public var anchorY: Double
    public var anchorWidth: Double
    public var anchorHeight: Double
    public var overlapsHighlight: Bool
    public var pageHighlightCount: Int

    public init(
        selectedText: String, contextSentence: String, highlightStart: Int = 0, highlightEnd: Int = 0,
        note: String = "", meaning: String = "", skill: Skill = .reading, sourceTest: String = "",
        sourceURL: String = "", anchorX: Double = 0, anchorY: Double = 0, anchorWidth: Double = 0,
        anchorHeight: Double = 0, overlapsHighlight: Bool = false, pageHighlightCount: Int = 0
    ) {
        self.selectedText = selectedText
        self.contextSentence = contextSentence
        self.highlightStart = highlightStart
        self.highlightEnd = highlightEnd
        self.note = note
        self.meaning = meaning
        self.skill = skill
        self.sourceTest = sourceTest
        self.sourceURL = sourceURL
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.anchorWidth = anchorWidth
        self.anchorHeight = anchorHeight
        self.overlapsHighlight = overlapsHighlight
        self.pageHighlightCount = pageHighlightCount
    }

    private enum CodingKeys: String, CodingKey {
        case selectedText, contextSentence, highlightStart, highlightEnd, note, meaning, skill
        case sourceTest, sourceURL, anchorX, anchorY, anchorWidth, anchorHeight, overlapsHighlight, pageHighlightCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            selectedText: try c.req(.selectedText), contextSentence: try c.req(.contextSentence),
            highlightStart: try c.def(.highlightStart, 0), highlightEnd: try c.def(.highlightEnd, 0),
            note: try c.def(.note, ""), meaning: try c.decodeIfPresent(String.self, forKey: .meaning) ?? "",
            skill: try c.def(.skill, .reading), sourceTest: try c.def(.sourceTest, ""),
            sourceURL: try c.def(.sourceURL, ""), anchorX: try c.def(.anchorX, 0), anchorY: try c.def(.anchorY, 0),
            anchorWidth: try c.def(.anchorWidth, 0), anchorHeight: try c.def(.anchorHeight, 0),
            overlapsHighlight: try c.def(.overlapsHighlight, false), pageHighlightCount: try c.def(.pageHighlightCount, 0)
        )
    }
}

public struct DashboardSkillAverages: Codable, Hashable, Sendable {
    public let listening: Double?
    public let reading: Double?
    public let writing: Double?
    public let speaking: Double?

    public init(listening: Double?, reading: Double?, writing: Double?, speaking: Double?) {
        self.listening = listening
        self.reading = reading
        self.writing = writing
        self.speaking = speaking
    }

    public subscript(skill: Skill) -> Double? {
        switch skill {
        case .listening: return listening
        case .reading: return reading
        case .writing: return writing
        case .speaking: return speaking
        }
    }

    private enum CodingKeys: String, CodingKey { case listening, reading, writing, speaking }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encOrNil(listening, forKey: .listening)
        try c.encOrNil(reading, forKey: .reading)
        try c.encOrNil(writing, forKey: .writing)
        try c.encOrNil(speaking, forKey: .speaking)
    }
}

public struct DashboardOverallResult: Codable, Hashable, Sendable {
    public let overall: Double?
    public let skills: DashboardSkillAverages

    public init(overall: Double?, skills: DashboardSkillAverages) {
        self.overall = overall
        self.skills = skills
    }

    private enum CodingKeys: String, CodingKey { case overall, skills }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encOrNil(overall, forKey: .overall)
        try c.encode(skills, forKey: .skills)
    }
}

public struct SkillTrendPoint: Codable, Identifiable, Hashable, Sendable {
    public var id: Int64 { logId }
    public let logId: Int64
    public let practicedDate: String
    public let date: Date
    public let skill: Skill
    public let bandScore: Double
    public let testName: String

    public init(logId: Int64, practicedDate: String, date: Date, skill: Skill, bandScore: Double, testName: String) {
        self.logId = logId
        self.practicedDate = practicedDate
        self.date = date
        self.skill = skill
        self.bandScore = bandScore
        self.testName = testName
    }
}

public struct ErrorTypeStat: Codable, Identifiable, Hashable, Sendable {
    public var id: String { errorType }
    public let errorType: String
    public let displayName: String
    public let shortName: String
    public let count: Int
    public let percentage: Double
    public var ratio: Double { percentage / 100.0 }
}

public struct PartAccuracyStat: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { part }
    public let part: Int
    public let label: String
    public let correctCount: Int
    public let totalCount: Int
    public let accuracyPercent: Double
    public var accuracy: Double { totalCount > 0 ? Double(correctCount) / Double(totalCount) : 0.0 }

    public init(part: Int, label: String, correctCount: Int, totalCount: Int, accuracyPercent: Double) {
        self.part = part
        self.label = label
        self.correctCount = correctCount
        self.totalCount = totalCount
        self.accuracyPercent = accuracyPercent
    }
    public static func emptyParts(_ range: ClosedRange<Int>) -> [PartAccuracyStat] {
        range.map { PartAccuracyStat(part: $0, label: "P\($0)", correctCount: 0, totalCount: 0, accuracyPercent: 0) }
    }
}

public struct CriteriaScoreItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String { code }
    public let code: String
    public let label: String
    public let score: Double
}

public struct WritingCriteriaAverage: Codable, Hashable, Sendable {
    public var tr: Double = 0
    public var cc: Double = 0
    public var lr: Double = 0
    public var gra: Double = 0
    public var gradedCount: Int = 0
    public static let empty = WritingCriteriaAverage()

    public var hasData: Bool { gradedCount > 0 }
    public var items: [CriteriaScoreItem] {
        [("TR", tr), ("CC", cc), ("LR", lr), ("GRA", gra)].map { CriteriaScoreItem(code: $0.0, label: $0.0, score: $0.1) }
    }
    private enum CodingKeys: String, CodingKey {
        case tr, cc, lr, gra
        case gradedCount = "graded_count"
    }
}

public struct SpeakingCriteriaAverage: Codable, Hashable, Sendable {
    public var fc: Double = 0
    public var lr: Double = 0
    public var gra: Double = 0
    public var p: Double = 0
    public var sessionCount: Int = 0
    public static let empty = SpeakingCriteriaAverage()

    public var hasData: Bool { sessionCount > 0 }
    public var items: [CriteriaScoreItem] {
        [("FC", fc), ("LR", lr), ("GRA", gra), ("P", p)].map { CriteriaScoreItem(code: $0.0, label: $0.0, score: $0.1) }
    }
    private enum CodingKeys: String, CodingKey {
        case fc, lr, gra, p
        case sessionCount = "session_count"
    }
}

public struct WritingTaskAverageStat: Codable, Identifiable, Hashable, Sendable {
    public var id: String { taskType.rawValue }
    public let taskType: WritingTaskType
    public let averageBand: Double
    public let count: Int
    public var label: String { taskType.displayName }
    public static let emptyTasks: [WritingTaskAverageStat] = [
        WritingTaskAverageStat(taskType: .task1, averageBand: 0, count: 0),
        WritingTaskAverageStat(taskType: .task2, averageBand: 0, count: 0),
    ]

    private enum CodingKeys: String, CodingKey {
        case taskType = "task_type"
        case averageBand = "average_band"
        case count
    }
}

public struct SpeakingScorePoint: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let practicedDate: String
    public let bandOverall: Double
    public let topicTitle: String

    public var shortDateLabel: String {
        let parts = practicedDate.split(separator: "-")
        return parts.count >= 3 ? "\(parts[1])/\(parts[2].prefix(2))" : practicedDate
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case practicedDate = "practiced_date"
        case bandOverall = "band_overall"
        case topicTitle = "topic_title"
    }
}

public struct DashboardDiagnostics: Hashable, Sendable {
    public let weakestSkill: Skill
    public let listeningErrors: [ErrorTypeStat]
    public let listeningParts: [PartAccuracyStat]
    public let readingErrors: [ErrorTypeStat]
    public let readingPassages: [PartAccuracyStat]
    public let writingCriteria: WritingCriteriaAverage
    public let writingTasks: [WritingTaskAverageStat]
    public let speakingCriteria: SpeakingCriteriaAverage
    public let recentSpeaking: [SpeakingScorePoint]

    public init(
        weakestSkill: Skill = .listening,
        listeningErrors: [ErrorTypeStat] = [],
        listeningParts: [PartAccuracyStat] = PartAccuracyStat.emptyParts(1...4),
        readingErrors: [ErrorTypeStat] = [],
        readingPassages: [PartAccuracyStat] = PartAccuracyStat.emptyParts(1...3),
        writingCriteria: WritingCriteriaAverage = .empty,
        writingTasks: [WritingTaskAverageStat] = WritingTaskAverageStat.emptyTasks,
        speakingCriteria: SpeakingCriteriaAverage = .empty,
        recentSpeaking: [SpeakingScorePoint] = []
    ) {
        self.weakestSkill = weakestSkill
        self.listeningErrors = listeningErrors
        self.listeningParts = listeningParts
        self.readingErrors = readingErrors
        self.readingPassages = readingPassages
        self.writingCriteria = writingCriteria
        self.writingTasks = writingTasks
        self.speakingCriteria = speakingCriteria
        self.recentSpeaking = recentSpeaking
    }
}

public struct DashboardSkillPracticeVolume: Codable, Identifiable, Hashable, Sendable {
    public var id: String { skill.rawValue }
    public let skill: Skill
    public let completeTestCount: Int
    public let inProgressTestCount: Int
    public let standaloneCount: Int

    public init(skill: Skill, completeTestCount: Int, inProgressTestCount: Int, standaloneCount: Int) {
        self.skill = skill
        self.completeTestCount = completeTestCount
        self.inProgressTestCount = inProgressTestCount
        self.standaloneCount = standaloneCount
    }

    private enum CodingKeys: String, CodingKey {
        case skill
        case completeTestCount = "complete_test_count"
        case inProgressTestCount = "in_progress_test_count"
        case standaloneCount = "standalone_count"
    }
}

public struct DashboardPracticeVolume: Codable, Hashable, Sendable {
    public let totalCompleteTests: Int
    public let recent7dCompleteTests: Int
    public let bySkill: [DashboardSkillPracticeVolume]

    public init(totalCompleteTests: Int, recent7dCompleteTests: Int, bySkill: [DashboardSkillPracticeVolume]) {
        self.totalCompleteTests = totalCompleteTests
        self.recent7dCompleteTests = recent7dCompleteTests
        self.bySkill = bySkill
    }

    public static let empty = DashboardPracticeVolume(
        totalCompleteTests: 0,
        recent7dCompleteTests: 0,
        bySkill: Skill.allCases.map {
            DashboardSkillPracticeVolume(skill: $0, completeTestCount: 0, inProgressTestCount: 0, standaloneCount: 0)
        }
    )

    private enum CodingKeys: String, CodingKey {
        case totalCompleteTests = "total_complete_tests"
        case recent7dCompleteTests = "recent_7d_complete_tests"
        case bySkill = "by_skill"
    }
}

public enum DashboardPendingReviewKind: String, Codable, Hashable, Sendable {
    case pendingDrills = "pending_drills"
    case pendingGrading = "pending_grading"
    case missingDrills = "missing_drills"
}

public struct DashboardPendingReviewItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let skill: Skill
    public let title: String
    public let kind: DashboardPendingReviewKind
    public let passedDrillCount: Int
    public let totalDrillCount: Int
    public let pendingUnitCount: Int
    public let totalUnitCount: Int
    public let latestPracticedDate: String
    public let targetRecordId: Int64
    public let targetPreferredPart: Int?

    public init(
        id: String, skill: Skill, title: String, kind: DashboardPendingReviewKind,
        passedDrillCount: Int, totalDrillCount: Int, pendingUnitCount: Int, totalUnitCount: Int,
        latestPracticedDate: String, targetRecordId: Int64, targetPreferredPart: Int?
    ) {
        self.id = id
        self.skill = skill
        self.title = title
        self.kind = kind
        self.passedDrillCount = passedDrillCount
        self.totalDrillCount = totalDrillCount
        self.pendingUnitCount = pendingUnitCount
        self.totalUnitCount = totalUnitCount
        self.latestPracticedDate = latestPracticedDate
        self.targetRecordId = targetRecordId
        self.targetPreferredPart = targetPreferredPart
    }

    private enum CodingKeys: String, CodingKey {
        case id, skill, title, kind
        case passedDrillCount = "passed_drill_count"
        case totalDrillCount = "total_drill_count"
        case pendingUnitCount = "pending_unit_count"
        case totalUnitCount = "total_unit_count"
        case latestPracticedDate = "latest_practiced_date"
        case targetRecordId = "target_record_id"
        case targetPreferredPart = "target_preferred_part"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(skill, forKey: .skill)
        try c.encode(title, forKey: .title)
        try c.encode(kind, forKey: .kind)
        try c.encode(passedDrillCount, forKey: .passedDrillCount)
        try c.encode(totalDrillCount, forKey: .totalDrillCount)
        try c.encode(pendingUnitCount, forKey: .pendingUnitCount)
        try c.encode(totalUnitCount, forKey: .totalUnitCount)
        try c.encode(latestPracticedDate, forKey: .latestPracticedDate)
        try c.encode(targetRecordId, forKey: .targetRecordId)
        try c.encOrNil(targetPreferredPart, forKey: .targetPreferredPart)
    }
}

public struct DashboardClipLoopSummary: Codable, Hashable, Sendable {
    public let readyDueCount: Int
    public let readyUnmasteredCount: Int
    public let dueSpotCheckCount: Int
    public let unmasteredCount: Int
    public let coolingDownCount: Int
    public let earliestNextReadyDays: Int?
    public let masteredCount: Int
    public let totalCount: Int
    public let needsEnrichmentCount: Int

    public init(
        readyDueCount: Int, readyUnmasteredCount: Int, dueSpotCheckCount: Int,
        unmasteredCount: Int, coolingDownCount: Int, earliestNextReadyDays: Int?,
        masteredCount: Int, totalCount: Int, needsEnrichmentCount: Int
    ) {
        self.readyDueCount = readyDueCount
        self.readyUnmasteredCount = readyUnmasteredCount
        self.dueSpotCheckCount = dueSpotCheckCount
        self.unmasteredCount = unmasteredCount
        self.coolingDownCount = coolingDownCount
        self.earliestNextReadyDays = earliestNextReadyDays
        self.masteredCount = masteredCount
        self.totalCount = totalCount
        self.needsEnrichmentCount = needsEnrichmentCount
    }

    public static let empty = DashboardClipLoopSummary(
        readyDueCount: 0, readyUnmasteredCount: 0, dueSpotCheckCount: 0,
        unmasteredCount: 0, coolingDownCount: 0, earliestNextReadyDays: nil,
        masteredCount: 0, totalCount: 0, needsEnrichmentCount: 0
    )

    private enum CodingKeys: String, CodingKey {
        case readyDueCount = "ready_due_count"
        case readyUnmasteredCount = "ready_unmastered_count"
        case dueSpotCheckCount = "due_spot_check_count"
        case unmasteredCount = "unmastered_count"
        case coolingDownCount = "cooling_down_count"
        case earliestNextReadyDays = "earliest_next_ready_days"
        case masteredCount = "mastered_count"
        case totalCount = "total_count"
        case needsEnrichmentCount = "needs_enrichment_count"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(readyDueCount, forKey: .readyDueCount)
        try c.encode(readyUnmasteredCount, forKey: .readyUnmasteredCount)
        try c.encode(dueSpotCheckCount, forKey: .dueSpotCheckCount)
        try c.encode(unmasteredCount, forKey: .unmasteredCount)
        try c.encode(coolingDownCount, forKey: .coolingDownCount)
        try c.encOrNil(earliestNextReadyDays, forKey: .earliestNextReadyDays)
        try c.encode(masteredCount, forKey: .masteredCount)
        try c.encode(totalCount, forKey: .totalCount)
        try c.encode(needsEnrichmentCount, forKey: .needsEnrichmentCount)
    }
}

public struct DashboardClosedLoopSummary: Codable, Hashable, Sendable {
    public let practiceVolume: DashboardPracticeVolume
    public let pendingReviews: [DashboardPendingReviewItem]
    public let pendingCaptureCount: Int
    public let clipLoop: DashboardClipLoopSummary

    public init(
        practiceVolume: DashboardPracticeVolume = .empty,
        pendingReviews: [DashboardPendingReviewItem] = [],
        pendingCaptureCount: Int = 0,
        clipLoop: DashboardClipLoopSummary = .empty
    ) {
        self.practiceVolume = practiceVolume
        self.pendingReviews = pendingReviews
        self.pendingCaptureCount = pendingCaptureCount
        self.clipLoop = clipLoop
    }

    public static let empty = DashboardClosedLoopSummary()

    private enum CodingKeys: String, CodingKey {
        case practiceVolume = "practice_volume"
        case pendingReviews = "pending_reviews"
        case pendingCaptureCount = "pending_capture_count"
        case clipLoop = "clip_loop"
    }
}

public struct DashboardSnapshot: Hashable, Sendable {
    public let config: TargetConfig
    public let countdownDays: Int?
    public let overallResult: DashboardOverallResult
    public let trendPoints: [SkillTrendPoint]
    public let diagnostics: DashboardDiagnostics
    public let closedLoop: DashboardClosedLoopSummary
    public var pendingCaptureCount: Int { closedLoop.pendingCaptureCount }

    public init(
        config: TargetConfig, countdownDays: Int?, overallResult: DashboardOverallResult,
        trendPoints: [SkillTrendPoint], diagnostics: DashboardDiagnostics = DashboardDiagnostics(),
        closedLoop: DashboardClosedLoopSummary = .empty
    ) {
        self.config = config
        self.countdownDays = countdownDays
        self.overallResult = overallResult
        self.trendPoints = trendPoints
        self.diagnostics = diagnostics
        self.closedLoop = closedLoop
    }
}

public struct CapturedQuestionDraft: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { qNum }
    public let qNum: Int
    public let part: Int
    public let questionType: String
    public let questionText: String
    public let userAnswer: String
    public let correctAnswer: String
    public let isCorrect: Bool
    public var isGuessed: Bool
    public var autoErrorType: String
    public let groupIndex: Int?
    public let options: [QuestionOption]
    public let officialExplanation: String

    public init(
        qNum: Int, part: Int, questionType: String = "", questionText: String = "",
        userAnswer: String, correctAnswer: String, isCorrect: Bool, isGuessed: Bool = false,
        autoErrorType: String = "", groupIndex: Int? = nil,
        options: [QuestionOption] = [], officialExplanation: String = ""
    ) {
        self.qNum = qNum
        self.part = part
        self.questionType = questionType
        self.questionText = questionText
        self.userAnswer = userAnswer
        self.correctAnswer = correctAnswer
        self.isCorrect = isCorrect
        self.isGuessed = isGuessed
        self.autoErrorType = autoErrorType
        self.groupIndex = groupIndex
        self.options = options
        self.officialExplanation = officialExplanation
    }

    public var optionsJSON: String { LenientJSON.encodeArray(options) }

    private enum CodingKeys: String, CodingKey {
        case part, options
        case qNum = "q_num"
        case questionType = "question_type"
        case questionText = "question_text"
        case userAnswer = "user_answer"
        case correctAnswer = "correct_answer"
        case isCorrect = "is_correct"
        case isGuessed = "is_guessed"
        case autoErrorType = "auto_error_type"
        case groupIndex = "group_index"
        case officialExplanation = "official_explanation"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case transcriptExcerpt = "transcript_excerpt"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawExplanation = try c.def(.officialExplanation, "")
        let legacyTranscript = (try? decoder.container(keyedBy: LegacyCodingKeys.self))?.decStr(.transcriptExcerpt) ?? ""
        self.init(
            qNum: try c.req(.qNum), part: try c.def(.part, 1),
            questionType: try c.def(.questionType, ""), questionText: try c.def(.questionText, ""),
            userAnswer: try c.def(.userAnswer, ""), correctAnswer: try c.def(.correctAnswer, ""),
            isCorrect: try c.req(.isCorrect), isGuessed: try c.def(.isGuessed, false),
            autoErrorType: try c.def(.autoErrorType, ""),
            groupIndex: try c.opt(.groupIndex), options: try c.def(.options, []),
            officialExplanation: DataDomainUtil.nonEmpty(rawExplanation) ?? legacyTranscript
        )
    }
}

public struct CapturedObjectiveTestDraft: Codable, Hashable, Sendable {
    public let skill: Skill
    public var testName: String
    public var practicedDate: String
    public var rawScore: Int
    public var bandScore: Double?
    public var totalQuestions: Int
    public var partBreakdown: [String: Int]
    public var items: [CapturedQuestionDraft]
    public var notes: String
    public var captureFingerprint: String
    public var sourceUrl: String
    public var materials: [PracticeMaterialDraft]

    public init(
        skill: Skill, testName: String,
        practicedDate: String = DateFormatting.todayISODate(),
        rawScore: Int, bandScore: Double?, totalQuestions: Int? = nil,
        partBreakdown: [String: Int], items: [CapturedQuestionDraft], notes: String = "",
        captureFingerprint: String = "", sourceUrl: String = "", materials: [PracticeMaterialDraft] = []
    ) {
        self.skill = skill
        self.testName = testName
        self.practicedDate = practicedDate
        self.rawScore = rawScore
        self.bandScore = bandScore
        self.totalQuestions = totalQuestions ?? items.count
        self.partBreakdown = partBreakdown
        self.items = items
        self.notes = notes
        self.captureFingerprint = captureFingerprint
        self.sourceUrl = sourceUrl
        self.materials = materials
    }

    public var resolvedTotalQuestions: Int { totalQuestions > 0 ? totalQuestions : items.count }
    public var isSingleSection: Bool { resolvedTotalQuestions < BandCalculator.fullTestMinimumQuestions || bandScore == nil }
}

public struct CapturedWritingDraft: Codable, Hashable, Sendable {
    public var taskType: WritingTaskType
    public var testName: String
    public var promptText: String
    public var essayText: String
    public var wordCount: Int
    public var durationSec: Int
    public var imageUrl: String
    public var imagePath: String
    public var extraImageUrls: [String]
    public var extraImagePaths: [String]
    public var captureFingerprint: String
    public var sourceUrl: String

    public init(
        taskType: WritingTaskType, testName: String, promptText: String, essayText: String,
        wordCount: Int, durationSec: Int = 0, imageUrl: String = "", imagePath: String = "",
        captureFingerprint: String = "", sourceUrl: String = "",
        extraImageUrls: [String] = [], extraImagePaths: [String] = []
    ) {
        self.taskType = taskType
        self.testName = testName
        self.promptText = promptText
        self.essayText = essayText
        self.wordCount = wordCount
        self.durationSec = durationSec
        self.imageUrl = imageUrl
        self.imagePath = imagePath
        self.extraImageUrls = extraImageUrls
        self.extraImagePaths = extraImagePaths
        self.captureFingerprint = captureFingerprint
        self.sourceUrl = sourceUrl
    }
}

public struct PersistedSpeakingTurnStamp: Equatable, Hashable, Sendable {
    public var userAudioUrl: String = ""
    public var userAudioLocalPath: String = ""
    public var questionAudioUrl: String = ""
    public var questionAudioLocalPath: String = ""

    private static func canonicalMediaURL(_ raw: String) -> String { AttachmentStore.canonicalRemoteURLKey(raw) ?? "" }

    public func hasUserAudioChanged(comparedTo incoming: PersistedSpeakingTurnStamp) -> Bool {
        let inLocal = incoming.userAudioLocalPath.trimmed
        let exLocal = userAudioLocalPath.trimmed
        let inUrl = Self.canonicalMediaURL(incoming.userAudioUrl)
        let exUrl = Self.canonicalMediaURL(userAudioUrl)
        if inLocal.isEmpty && inUrl.isEmpty { return false }
        if exLocal.isEmpty && exUrl.isEmpty { return true }
        if !inLocal.isEmpty && !exLocal.isEmpty { return inLocal != exLocal }
        if exLocal.isEmpty { return !inUrl.isEmpty && inUrl != exUrl }
        return !inUrl.isEmpty && !exUrl.isEmpty && inUrl != exUrl
    }

    public func needsUpgrade(for incoming: PersistedSpeakingTurnStamp) -> Bool {
        func needsTrack(exLocal: String, inLocal: String, exUrl: String, inUrl: String, allowUrlChange: Bool) -> Bool {
            guard exLocal.trimmed.isEmpty else { return false }
            if !inLocal.trimmed.isEmpty { return true }
            let iu = Self.canonicalMediaURL(inUrl)
            let eu = Self.canonicalMediaURL(exUrl)
            return !iu.isEmpty && (eu.isEmpty || (allowUrlChange && iu != eu))
        }
        return hasUserAudioChanged(comparedTo: incoming)
            || needsTrack(
                exLocal: userAudioLocalPath, inLocal: incoming.userAudioLocalPath,
                exUrl: userAudioUrl, inUrl: incoming.userAudioUrl, allowUrlChange: false
            )
            || needsTrack(
                exLocal: questionAudioLocalPath, inLocal: incoming.questionAudioLocalPath,
                exUrl: questionAudioUrl, inUrl: incoming.questionAudioUrl, allowUrlChange: true
            )
    }
}

public struct CapturedSpeakingQuestionDraft: Codable, Identifiable, Hashable, Sendable {
    public var id: String { normalizedMergeKey }
    public var part: Int
    public var turnOrder: Int
    public var sourceQuestionKey: String
    public var examinerQuestion: String
    public var questionAudioUrl: String
    public var questionAudioLocalPath: String
    public var questionAudioDurationSec: Double?
    public var userAudioUrl: String
    public var userAudioLocalPath: String
    public var userAudioDurationSec: Double?
    public var userTranscript: String

    public init(
        part: Int = 1, turnOrder: Int = 1, sourceQuestionKey: String = "", examinerQuestion: String = "",
        questionAudioUrl: String = "", questionAudioLocalPath: String = "", questionAudioDurationSec: Double? = nil,
        userAudioUrl: String = "", userAudioLocalPath: String = "", userAudioDurationSec: Double? = nil,
        userTranscript: String = ""
    ) {
        self.part = min(3, max(1, part))
        self.turnOrder = max(1, turnOrder)
        self.sourceQuestionKey = sourceQuestionKey
        self.examinerQuestion = examinerQuestion
        self.questionAudioUrl = questionAudioUrl
        self.questionAudioLocalPath = questionAudioLocalPath
        self.questionAudioDurationSec = questionAudioDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.userAudioUrl = userAudioUrl
        self.userAudioLocalPath = userAudioLocalPath
        self.userAudioDurationSec = userAudioDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.userTranscript = userTranscript
    }

    public var normalizedMergeKey: String { DataDomainUtil.nonEmpty(sourceQuestionKey) ?? "p\(part)#\(turnOrder)" }
    public var hasUserAudio: Bool { !userAudioLocalPath.trimmed.isEmpty || !userAudioUrl.trimmed.isEmpty }
    public var hasQuestionAudio: Bool { !questionAudioLocalPath.trimmed.isEmpty || !questionAudioUrl.trimmed.isEmpty }

    public var audioStamp: PersistedSpeakingTurnStamp {
        PersistedSpeakingTurnStamp(
            userAudioUrl: userAudioUrl.trimmed, userAudioLocalPath: userAudioLocalPath.trimmed,
            questionAudioUrl: questionAudioUrl.trimmed, questionAudioLocalPath: questionAudioLocalPath.trimmed
        )
    }

    private enum CodingKeys: String, CodingKey {
        case part
        case turnOrder = "turn_order"
        case sourceQuestionKey = "source_question_key"
        case examinerQuestion = "examiner_question"
        case questionAudioUrl = "question_audio_url"
        case questionAudioLocalPath = "question_audio_local_path"
        case questionAudioDurationSec = "question_audio_duration_sec"
        case userAudioUrl = "user_audio_url"
        case userAudioLocalPath = "user_audio_local_path"
        case userAudioDurationSec = "user_audio_duration_sec"
        case userTranscript = "user_transcript"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            part: c.decInt(.part) ?? 1, turnOrder: c.decInt(.turnOrder) ?? 1,
            sourceQuestionKey: c.decStr(.sourceQuestionKey), examinerQuestion: c.decStr(.examinerQuestion),
            questionAudioUrl: c.decStr(.questionAudioUrl), questionAudioLocalPath: c.decStr(.questionAudioLocalPath),
            questionAudioDurationSec: c.decDbl(.questionAudioDurationSec),
            userAudioUrl: c.decStr(.userAudioUrl), userAudioLocalPath: c.decStr(.userAudioLocalPath),
            userAudioDurationSec: c.decDbl(.userAudioDurationSec),
            userTranscript: c.decStr(.userTranscript)
        )
    }
}

public struct CapturedSpeakingDraft: Codable, Hashable, Sendable {
    public var topicTitle: String
    public var partScope: String
    public var practicedDate: String
    public var questions: [CapturedSpeakingQuestionDraft]
    public var captureFingerprint: String
    public var sourceUrl: String

    public init(
        topicTitle: String, partScope: String = "",
        practicedDate: String = DateFormatting.todayISODate(),
        questions: [CapturedSpeakingQuestionDraft], captureFingerprint: String = "", sourceUrl: String = ""
    ) {
        self.topicTitle = topicTitle
        self.partScope = partScope
        self.practicedDate = practicedDate
        self.questions = questions
        self.captureFingerprint = captureFingerprint
        self.sourceUrl = sourceUrl
    }

    public var recordedQuestionCount: Int { questions.filter(\.hasUserAudio).count }

    private enum CodingKeys: String, CodingKey {
        case topicTitle = "topic_title"
        case partScope = "part_scope"
        case practicedDate = "practiced_date"
        case questions
        case captureFingerprint = "capture_fingerprint"
        case sourceUrl = "source_url"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            topicTitle: c.decStr(.topicTitle), partScope: c.decStr(.partScope),
            practicedDate: DataDomainUtil.nonEmpty(c.decStr(.practicedDate)) ?? DateFormatting.todayISODate(),
            questions: c.decLossy(CapturedSpeakingQuestionDraft.self, .questions),
            captureFingerprint: c.decStr(.captureFingerprint), sourceUrl: c.decStr(.sourceUrl)
        )
    }
}

public struct RawSnapshotDraft: Codable, Hashable, Sendable {
    public var sourceUrl: String
    public var pageTitle: String
    public var skillHint: String
    public var payloadJson: String
    public var status: RawCaptureStatus
    public var linkedLogId: Int64?

    public init(
        sourceUrl: String, pageTitle: String = "", skillHint: String = "unknown",
        payloadJson: String, status: RawCaptureStatus = .pending, linkedLogId: Int64? = nil
    ) {
        self.sourceUrl = sourceUrl
        self.pageTitle = pageTitle
        self.skillHint = skillHint
        self.payloadJson = payloadJson
        self.status = status
        self.linkedLogId = linkedLogId
    }
}

public enum CaptureDraft: Hashable, Sendable {
    case objectiveTest(CapturedObjectiveTestDraft)
    case writing(CapturedWritingDraft)
    case speaking(CapturedSpeakingDraft)
    case snapshot(RawSnapshotDraft)
}

extension CaptureDraft: Encodable {
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LenientJSON.DynamicKey.self)
        switch self {
        case .objectiveTest(let d):
            try c.put("mode", "structured")
            try c.put("skill", d.skill.rawValue)
            try c.put("test_name", d.testName)
            try c.put("raw_score", d.rawScore)
            try c.putNil("band_score", d.bandScore)
            try c.put("total_questions", d.resolvedTotalQuestions)
            try c.put("part_breakdown", d.partBreakdown)
            try c.put("items", d.items)
            try c.put("source_url", d.sourceUrl)
            try c.put("materials", d.materials)
        case .writing(let d):
            try c.put("mode", "structured")
            try c.put("skill", Skill.writing.rawValue)
            try c.put("task_type", d.taskType.rawValue)
            try c.put("test_name", d.testName)
            try c.put("prompt_text", d.promptText)
            try c.put("essay_text", d.essayText)
            try c.put("word_count", d.wordCount)
            try c.put("duration_sec", d.durationSec)
            try c.put("image_url", d.imageUrl)
            try c.put("extra_image_urls", d.extraImageUrls)
            try c.put("source_url", d.sourceUrl)
        case .speaking(let d):
            try c.put("mode", "structured")
            try c.put("skill", Skill.speaking.rawValue)
            try c.put("topic_title", d.topicTitle)
            try c.put("part_scope", d.partScope)
            try c.put("practiced_date", d.practicedDate)
            try c.put("questions", d.questions)
            try c.put("capture_fingerprint", d.captureFingerprint)
            try c.put("source_url", d.sourceUrl)
        case .snapshot(let d):
            try c.put("mode", "snapshot")
            try c.put("status", d.status.rawValue)
            try c.put("source_url", d.sourceUrl)
            try c.put("page_title", d.pageTitle)
            try c.put("skill_hint", d.skillHint)
            try c.put("payload_json", d.payloadJson)
        }
    }
}

public enum DateFormatting {
    private struct DateCacheKey: Hashable {
        let packedYMD: Int64
        let timeZone: TimeZone
    }
    private static let isoDateCacheLock = UnfairLock()
    private static var isoDateCache: [DateCacheKey: Date] = [:]
    private static var localISODateCache: [Int64: Date] = [:]
    private static var localISODateCacheTZSignature: LocalTZSignature?

    internal struct LocalTZSignature: Equatable {
        let baseOffset: Int
        let dstOffset: Int
        let tzEnv: String?
    }

    internal static func localYMD(for date: Date) -> (year: Int, month: Int, day: Int)? {
        guard date.timeIntervalSince1970.isFinite else { return nil }
        var t = time_t(floor(date.timeIntervalSince1970))
        var tmVal = tm()
        return localtime_r(&t, &tmVal) != nil ? (Int(tmVal.tm_year) + 1900, Int(tmVal.tm_mon) + 1, Int(tmVal.tm_mday)) : nil
    }

    internal static func currentLocalTZSignature() -> LocalTZSignature {
        func gmtoff(_ epoch: time_t) -> Int {
            var t = epoch
            var tmVal = tm()
            return localtime_r(&t, &tmVal) != nil ? tmVal.tm_gmtoff : 0
        }
        return LocalTZSignature(baseOffset: gmtoff(0), dstOffset: gmtoff(15_552_000), tzEnv: getenv("TZ").map { String(cString: $0) })
    }

    @inline(__always)
    private static func packYMD(_ ymd: (year: Int, month: Int, day: Int)) -> Int64 {
        (Int64(ymd.year) << 9) | (Int64(ymd.month) << 5) | Int64(ymd.day)
    }

    private static func mktimeMidnight(year: Int, month: Int, day: Int) -> Date? {
        var t = tm()
        t.tm_year = Int32(year - 1900)
        t.tm_mon = Int32(month - 1)
        t.tm_mday = Int32(day)
        t.tm_isdst = -1
        let epoch = mktime(&t)
        guard epoch != -1, t.tm_year == Int32(year - 1900), t.tm_mon == Int32(month - 1), t.tm_mday == Int32(day) else { return nil }
        return Date(timeIntervalSince1970: Double(epoch))
    }

    private static func calendarMidnight(
        year: Int, month: Int, day: Int, calendar: Calendar, timeZone: TimeZone, validate: Bool = false
    ) -> Date? {
        let c = DateComponents(calendar: calendar, timeZone: timeZone, year: year, month: month, day: day)
        return (!validate || c.isValidDate(in: calendar)) ? calendar.date(from: c) : nil
    }

    internal static func parseLocalISODateFast(_ value: String, tzSignature: LocalTZSignature? = nil) -> Date? {
        guard let ymd = parseGregorianISODateYMD(value) else { return nil }
        guard (1970...2099).contains(ymd.year) else { return parseISODate(value) }
        let packed = packYMD(ymd)
        let sig = tzSignature ?? currentLocalTZSignature()
        if let hit = isoDateCacheLock.withLock({ localISODateCacheTZSignature == sig ? localISODateCache[packed] : nil }) { return hit }
        let resolved = mktimeMidnight(year: ymd.year, month: ymd.month, day: ymd.day) ?? calendarMidnight(
            year: ymd.year, month: ymd.month, day: ymd.day, calendar: Calendar(identifier: .gregorian), timeZone: TimeZone.current
        )
        guard let date = resolved else { return nil }
        isoDateCacheLock.withLock {
            if localISODateCacheTZSignature != sig || localISODateCache.count >= 512 {
                localISODateCache.removeAll(keepingCapacity: true)
                localISODateCacheTZSignature = sig
            }
            localISODateCache[packed] = date
        }
        return date
    }

    public static func todayISODate(date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return formatYMD(year: c.year ?? 2026, month: c.month ?? 1, day: c.day ?? 1)
    }

    internal static func formatYMD(year: Int, month: Int, day: Int) -> String {
        guard (0...9999).contains(year), (0...99).contains(month), (0...99).contains(day) else {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        @inline(__always) func d(_ v: Int) -> UInt8 { UInt8(48 + v % 10) }
        return String(decoding: [
            d(year / 1000), d(year / 100), d(year / 10), d(year), 45,
            d(month / 10), d(month), 45, d(day / 10), d(day),
        ], as: UTF8.self)
    }

    private static let monthDays = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    @inline(__always)
    internal static func isValidGregorianDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1 else { return false }
        let leap = month == 2 && year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return day <= (leap ? 29 : monthDays[month])
    }

    @inline(__always)
    internal static func civilDaysFromEpoch(year: Int, month: Int, day: Int) -> Int {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + (yoe * 365 + yoe / 4 - yoe / 100 + doy) - 719_468
    }

    private static func parseSplitYMD(_ value: String) -> (year: Int, month: Int, day: Int)? {
        let parts = value.trimmed.split(separator: "-")
        guard parts.count >= 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2].prefix(2)) else { return nil }
        return (y, m, d)
    }

    internal static func parseGregorianISODateYMD(_ value: String) -> (year: Int, month: Int, day: Int)? {
        var copy = value
        let fast: (Int, Int, Int)? = copy.withUTF8 { buf in
            let (s, e) = DataDomainUtil.trimASCIIBounds(buf)
            guard e - s >= 10, buf[s + 4] == 45, buf[s + 7] == 45,
                  let y = DataDomainUtil.parseASCIIInt(buf, start: s, length: 4),
                  let mo = DataDomainUtil.parseASCIIInt(buf, start: s + 5, length: 2),
                  let da = DataDomainUtil.parseASCIIInt(buf, start: s + 8, length: 2),
                  isValidGregorianDate(year: y, month: mo, day: da)
            else { return nil }
            return (y, mo, da)
        }
        if let fast { return fast }
        guard let ymd = parseSplitYMD(value), isValidGregorianDate(year: ymd.year, month: ymd.month, day: ymd.day) else { return nil }
        return ymd
    }

    public static func parseISODate(_ value: String, calendar: Calendar = .current) -> Date? {
        if calendar.identifier == .gregorian {
            guard let ymd = parseGregorianISODateYMD(value) else { return nil }
            let tz = calendar.timeZone
            if tz == TimeZone.current && (1970...2099).contains(ymd.year), let local = parseLocalISODateFast(value) { return local }
            let key = DateCacheKey(packedYMD: packYMD(ymd), timeZone: tz)
            if let cached = isoDateCacheLock.withLock({ isoDateCache[key] }) { return cached }
            let isUTC = tz.secondsFromGMT() == 0 && ["GMT", "UTC", "Etc/GMT", "Etc/UTC"].contains(tz.identifier)
            let resolved: Date? = isUTC
                ? Date(timeIntervalSince1970: Double(civilDaysFromEpoch(year: ymd.year, month: ymd.month, day: ymd.day)) * 86_400.0)
                : calendarMidnight(year: ymd.year, month: ymd.month, day: ymd.day, calendar: calendar, timeZone: tz)
            guard let date = resolved else { return nil }
            isoDateCacheLock.withLock {
                if isoDateCache.count >= 512 { isoDateCache.removeAll(keepingCapacity: true) }
                isoDateCache[key] = date
            }
            return date
        }
        guard let ymd = parseSplitYMD(value), (1...12).contains(ymd.month), (1...31).contains(ymd.day) else { return nil }
        return calendarMidnight(
            year: ymd.year, month: ymd.month, day: ymd.day, calendar: calendar, timeZone: calendar.timeZone, validate: true
        )
    }
}
