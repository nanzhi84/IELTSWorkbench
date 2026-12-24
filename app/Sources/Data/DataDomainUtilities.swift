import Foundation
import os

public enum DataDomainUtil {
    @inline(__always)
    static func isPureASCII(_ text: String) -> Bool {
        for b in text.utf8 where b >= 0x80 { return false }
        return true
    }

    @inline(__always)
    static func fastHashASCII(_ s: String, into hasher: inout Hasher) {
        let ok: Bool = s.utf8.withContiguousStorageIfAvailable { buf in
            let n = buf.count
            hasher.combine(n)
            if n == 0 { return true }
            guard let base = buf.baseAddress else { return false }
            let raw = UnsafeRawPointer(base)
            var i = 0
            var hi: UInt64 = 0
            while i + 8 <= n {
                hi |= raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                i += 8
            }
            if (hi & 0x8080_8080_8080_8080) != 0 { return false }
            while i < n {
                if base[i] >= 0x80 { return false }
                i += 1
            }
            if n >= 8 {
                hasher.combine(raw.loadUnaligned(as: UInt64.self))
                hasher.combine(raw.loadUnaligned(fromByteOffset: (n - 8) >> 1, as: UInt64.self))
                hasher.combine(raw.loadUnaligned(fromByteOffset: n - 8, as: UInt64.self))
            } else {
                var acc: UInt64 = 0
                for k in 0..<n { acc = (acc << 8) | UInt64(base[k]) }
                hasher.combine(acc)
            }
            return true
        } ?? false
        if !ok { hasher.combine(s) }
    }

    static func fnv1a64Hex(_ input: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in input.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        var chars = [UInt8](repeating: 0, count: 16)
        let hex: StaticString = "0123456789abcdef"
        hex.withUTF8Buffer { lut in
            for i in stride(from: 15, through: 0, by: -1) {
                chars[i] = lut[Int(h & 0xF)]
                h >>= 4
            }
        }
        return String(decoding: chars, as: UTF8.self)
    }
    @inline(__always) static func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b }
    @inline(__always) static func isASCIIDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) static func isASCIIWhitespace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
    @inline(__always) static func isASCIILetter(_ b: UInt8) -> Bool {
        let lo = b | 0x20
        return lo >= 0x61 && lo <= 0x7A
    }
    @inline(__always) static func isASCIIAlnum(_ b: UInt8) -> Bool { isASCIIDigit(b) || isASCIILetter(b) }

    @inline(__always)
    static func trimASCIIBounds(_ buf: UnsafeBufferPointer<UInt8>) -> (start: Int, end: Int) {
        var s = 0
        var e = buf.count
        while s < e && isASCIIWhitespace(buf[s]) { s += 1 }
        while e > s && isASCIIWhitespace(buf[e - 1]) { e -= 1 }
        return (s, e)
    }

    @inline(__always)
    static func isBlank(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        for b in text.utf8 {
            if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !isASCIIWhitespace(b) { return false }
        }
        return true
    }

    @inline(__always)
    static func trimWS(_ s: String) -> String {
        guard let f = s.unicodeScalars.first?.value, let l = s.unicodeScalars.last?.value else { return "" }
        let okF = (f > 0x20 && f < 0x7F) || (f >= 0x4E00 && f <= 0x9FFF)
        let okL = (l > 0x20 && l < 0x7F) || (l >= 0x4E00 && l <= 0x9FFF)
        return (okF && okL) ? s : s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @inline(__always)
    static func nonEmpty(_ value: String?) -> String? {
        guard let raw = value else { return nil }
        let t = trimWS(raw)
        return t.isEmpty ? nil : t
    }

    static func collapseWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if isPureASCII(text) {
            var needsRewrite = false
            var prevSpace = true
            for b in text.utf8 {
                if b <= 0x20 {
                    if b != 0x20 || prevSpace { needsRewrite = true }
                    prevSpace = true
                } else {
                    prevSpace = false
                }
            }
            if !needsRewrite && !prevSpace { return text }
            var out: [UInt8] = []
            out.reserveCapacity(text.utf8.count)
            var pending = false
            for b in text.utf8 {
                if isASCIIWhitespace(b) {
                    if !out.isEmpty { pending = true }
                } else {
                    if pending {
                        out.append(0x20)
                        pending = false
                    }
                    out.append(b)
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
        var prev = true
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x20 && !prev {
                prev = true
            } else if v <= 0x20 || v == 0x00A0 || (v >= 0x2000 && scalar.properties.isWhitespace) {
                prev = true
                break
            } else {
                prev = false
            }
        }
        guard prev else { return text }
        return text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    static func normalizeLineEndings(_ s: String, replacement: String = "\n") -> String {
        guard s.utf8.contains(0x0D) || (replacement != "\n" && s.utf8.contains(0x0A)) else { return s }
        let step = s.replacingOccurrences(of: "\r\n", with: replacement).replacingOccurrences(of: "\r", with: replacement)
        return replacement == "\n" ? step : step.replacingOccurrences(of: "\n", with: replacement)
    }

    static func normalizeSmartQuotes(_ s: String, includeDouble: Bool = true, includeDashes: Bool = false) -> String {
        guard s.utf8.contains(0xE2) else { return s }
        var out = s.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        if includeDouble { out = out.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"") }
        if includeDashes { out = out.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-") }
        return out
    }

    @inline(__always)
    static func containsUTF8Bytes(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        let nLen = needle.count, hLen = haystack.count
        guard nLen > 0, nLen <= hLen, let hBase = haystack.baseAddress else { return false }
        let first = needle[0], limit = hLen - nLen
        var i = 0
        while i <= limit {
            if hBase[i] == first {
                var j = 1
                while j < nLen && hBase[i + j] == needle[j] { j += 1 }
                if j == nLen { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    static func matchASCIIWord(_ buf: UnsafeBufferPointer<UInt8>, at pos: Int, lower: StaticString) -> Bool {
        let len = lower.utf8CodeUnitCount
        guard pos >= 0, pos + len <= buf.count else { return false }
        return lower.withUTF8Buffer { lit in
            for k in 0..<len where lowerASCII(buf[pos + k]) != lit[k] { return false }
            return true
        }
    }

    @inline(__always)
    static func parseASCIIInt(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, length: Int) -> Int? {
        guard start >= 0, start + length <= bytes.count else { return nil }
        var value = 0
        for idx in start..<(start + length) {
            let b = bytes[idx]
            guard isASCIIDigit(b) else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    @inline(__always)
    static func parse1To2Digits(_ buf: UnsafeBufferPointer<UInt8>, index i: inout Int) -> Int? {
        let end = buf.count
        var zeros = 0
        while i < end && buf[i] == 0x30 {
            zeros += 1
            i += 1
        }
        var digits = 0
        var value = 0
        while i < end && digits < 2 && isASCIIDigit(buf[i]) {
            value = value * 10 + Int(buf[i] - 0x30)
            i += 1
            digits += 1
        }
        if i < end && isASCIIDigit(buf[i]) { return nil }
        return digits == 0 ? (zeros > 0 ? 0 : nil) : value
    }

    @inline(__always)
    static func hasDigitAfterC(_ text: String) -> Bool {
        var prevC = false
        for b in text.utf8 {
            if prevC && isASCIIDigit(b) { return true }
            prevC = (b == 0x43 || b == 0x63)
        }
        return false
    }

    struct CompactCTMatch {
        let book: Int, test: Int, bookRange: Range<Int>, testRange: Range<Int>, task: WritingTaskType?, part: Int?
    }

    @inline(__always)
    static func parseCompactCT(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> CompactCTMatch? {
        let n = buf.count
        var i = start
        @inline(__always) func skipSeps() { while i < n && (buf[i] == 0x2D || buf[i] == 0x5F || buf[i] == 0x20) { i += 1 } }
        guard i < n && (buf[i] | 0x20) == 0x63 else { return nil }
        i += 1
        let bStart = i
        guard let book = parse1To2Digits(buf, index: &i) else { return nil }
        let bRange = bStart..<i
        skipSeps()
        guard i < n && (buf[i] | 0x20) == 0x74 else { return nil }
        i += 1
        let tStart = i
        guard let test = parse1To2Digits(buf, index: &i) else { return nil }
        let tRange = tStart..<i
        if i == n { return CompactCTMatch(book: book, test: test, bookRange: bRange, testRange: tRange, task: nil, part: nil) }
        skipSeps()
        guard i < n else { return nil }
        let lo = buf[i] | 0x20
        guard lo == 0x74 || lo == 0x70 else { return nil }
        let isTask = (lo == 0x74)
        if matchASCIIWord(buf, at: i, lower: isTask ? "task" : "part") {
            i += 4
            while i < n && buf[i] == 0x20 { i += 1 }
        } else { i += 1 }
        guard i + 1 == n, buf[i] >= 0x31 && buf[i] <= (isTask ? 0x32 : 0x34) else { return nil }
        return CompactCTMatch(
            book: book, test: test, bookRange: bRange, testRange: tRange,
            task: isTask ? (buf[i] == 0x31 ? .task1 : .task2) : nil,
            part: isTask ? nil : Int(buf[i] - 0x30)
        )
    }

    @inline(__always)
    static func skipLeadingJianBookPrefix(_ buf: UnsafeBufferPointer<UInt8>) -> Int? {
        let n = buf.count
        guard n >= 5 && buf[0] == 0xE5 && buf[1] == 0x89 && buf[2] == 0x91 else { return 0 }
        var i = 3
        while i < n && isASCIIDigit(buf[i]) { i += 1 }
        guard i > 3, i < n, buf[i] == 0x20 else { return nil }
        return i + 1
    }

    static func rx(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    final class BoundedCache<Key: Hashable, Value>: @unchecked Sendable {
        private struct State {
            var storage: [Key: Value] = [:]
            var order: [Key] = []
        }

        private let capacity: Int
        private let lock: OSAllocatedUnfairLock<State>

        init(capacity: Int) {
            self.capacity = max(16, capacity)
            var state = State()
            state.storage.reserveCapacity(self.capacity)
            state.order.reserveCapacity(self.capacity)
            self.lock = OSAllocatedUnfairLock(initialState: state)
        }

        @inline(__always) func get(_ key: Key) -> Value? { lock.withLockUnchecked { $0.storage.isEmpty ? nil : $0.storage[key] } }

        @inline(__always)
        func getOrInsert(_ key: Key, compute: () -> Value) -> Value {
            if let hit = get(key) { return hit }
            let val = compute()
            set(key, val)
            return val
        }

        func set(_ key: Key, _ value: Value) {
            lock.withLockUnchecked { state in
                if state.storage[key] == nil {
                    if state.storage.count >= capacity, !state.order.isEmpty {
                        let evict = max(1, capacity / 8)
                        for old in state.order.prefix(evict) { state.storage.removeValue(forKey: old) }
                        state.order.removeFirst(min(evict, state.order.count))
                    }
                    state.order.append(key)
                }
                state.storage[key] = value
            }
        }

        func removeAll(keepingCapacity: Bool = true) {
            lock.withLock { state in
                state.storage.removeAll(keepingCapacity: keepingCapacity)
                state.order.removeAll(keepingCapacity: keepingCapacity)
            }
        }
    }

    static let regexCache = BoundedCache<String, NSRegularExpression>(capacity: 256)

    public static func purgeMemoryCaches() {
        regexCache.removeAll(keepingCapacity: false)
    }

    static func cachedRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = options.isEmpty ? pattern : "\(options.rawValue)\0\(pattern)"
        if let hit = regexCache.get(key) { return hit }
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        regexCache.set(key, compiled)
        return compiled
    }

    @inline(__always)
    static func firstMatch(_ regex: NSRegularExpression?, in text: String) -> NSTextCheckingResult? {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    @inline(__always)
    static func matches(_ regex: NSRegularExpression?, in text: String) -> [NSTextCheckingResult] {
        regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
    }

    @inline(__always)
    static func capture(_ match: NSTextCheckingResult, _ group: Int, in text: String, trimmed: Bool = false) -> String? {
        guard group < match.numberOfRanges, match.range(at: group).location != NSNotFound,
              let r = Range(match.range(at: group), in: text)
        else { return nil }
        let s = String(text[r])
        return trimmed ? trimWS(s) : s
    }

    static func firstCapture(_ regex: NSRegularExpression?, in text: String, group: Int = 1) -> String? {
        firstMatch(regex, in: text).flatMap { capture($0, group, in: text) }
    }

    static func firstIntCapture(_ regex: NSRegularExpression?, in text: String) -> Int? {
        guard let m = firstMatch(regex, in: text) else { return nil }
        for idx in 1..<m.numberOfRanges {
            if let raw = capture(m, idx, in: text), let v = Int(raw) { return v }
        }
        return nil
    }

    static func replaceMatches(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func findFirstNonOverlappingRange(
        of needle: String, in haystack: String, excluding claimed: [Range<String.Index>]
    ) -> Range<String.Index>? {
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let r = haystack.range(of: needle, range: searchStart..<haystack.endIndex)
        {
            if !claimed.contains(where: { r.lowerBound < $0.upperBound && $0.lowerBound < r.upperBound }) { return r }
            guard r.lowerBound < haystack.endIndex else { break }
            searchStart = haystack.index(after: r.lowerBound)
        }
        return nil
    }

    static func validateNonOverlappingSlice(
        _ slice: String, in target: String, claimed: inout [Range<String.Index>],
        emptyMessage: String, overlapMessage: String, missingMessage: String, into errors: inout [String]
    ) {
        if isBlank(slice) {
            errors.append(emptyMessage)
        } else if let m = findFirstNonOverlappingRange(of: slice, in: target, excluding: claimed) {
            claimed.append(m)
        } else {
            errors.append(target.range(of: slice) != nil ? overlapMessage : missingMessage)
        }
    }

    @inline(__always)
    static func clampedBand(_ value: Double?) -> Double? {
        value.flatMap { ($0.isFinite && (0.0...9.0).contains($0)) ? $0 : nil }
    }

    static func decodeNonEmptyPayload<T: Decodable>(_ type: T.Type, from json: String, isValid: (T) -> Bool) -> T? {
        let trimmed = trimWS(json)
        guard !trimmed.isEmpty, trimmed != "{}", let data = trimmed.data(using: .utf8),
              let decoded = try? LenientJSON.decoder.decode(type, from: data), isValid(decoded)
        else { return nil }
        return decoded
    }

    static func resolveValidatedJSONObject<T: Codable>(
        payload: T?, isEmpty: (T) -> Bool, rawJSON: String?, fieldName: String
    ) throws -> String? {
        if let payload { return isEmpty(payload) ? "{}" : LenientJSON.encodeJSON(payload, fallback: "{}") }
        guard let raw = rawJSON else { return nil }
        let trimmed = trimWS(raw)
        let normalized = trimmed.isEmpty ? "{}" : trimmed
        guard let data = normalized.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else { throw DatabaseError.invalidData("\(fieldName) must be a valid JSON object.") }
        if parsed.isEmpty { return "{}" }
        let compactRaw = (try? JSONSerialization.data(
            withJSONObject: parsed, options: [.sortedKeys, .withoutEscapingSlashes]
        )).flatMap { String(data: $0, encoding: .utf8) } ?? normalized
        if let decoded = try? LenientJSON.decoder.decode(T.self, from: data), !isEmpty(decoded) {
            return LenientJSON.encodeJSON(decoded, fallback: compactRaw)
        }
        return compactRaw
    }

    static func isRemoteURL(_ raw: String) -> Bool {
        let lower = trimWS(raw).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    static func isLocalCachedPath(_ raw: String, in store: AttachmentStore?) -> Bool {
        guard let t = nonEmpty(raw), !isRemoteURL(t) else { return false }
        return store.map { $0.existingFileURL(forRelativePath: t) != nil } ?? true
    }

    private static let visualDiagramTypes: Set<String> = ["map", "map_labeling", "diagram", "diagram_labeling"]
    static func isVisualDiagramType(_ raw: String) -> Bool { visualDiagramTypes.contains(trimWS(raw).lowercased()) }

    static func nonEmptyLines(_ body: String) -> [String] {
        body.components(separatedBy: .newlines).compactMap(nonEmpty)
    }

    static func derivedFixId(_ category: String, _ originalSlice: String, _ replacement: String) -> String {
        "\(category)|\(originalSlice)|\(replacement)"
    }

    static func wordSet(_ spaceSeparated: String) -> Set<String> {
        Set(spaceSeparated.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

internal extension String {
    @inline(__always) var trimmed: String { DataDomainUtil.trimWS(self) }
}

internal extension Substring {
    @inline(__always) var trimmed: String { DataDomainUtil.trimWS(String(self)) }
}
