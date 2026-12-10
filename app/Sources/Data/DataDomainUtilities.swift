import Foundation

internal enum DataDomainUtil {
    @inline(__always)
    static func isPureASCII(_ text: String) -> Bool {
        for b in text.utf8 where b >= 0x80 { return false }
        return true
    }

    @inline(__always)
    static func lowerASCII(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b }

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }

    @inline(__always)
    static func isASCIILetter(_ b: UInt8) -> Bool {
        let lo = b | 0x20
        return lo >= 0x61 && lo <= 0x7A
    }

    @inline(__always)
    static func isASCIIAlnum(_ b: UInt8) -> Bool { (b >= 0x30 && b <= 0x39) || isASCIILetter(b) }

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
                if b == 0x20 {
                    if prevSpace { needsRewrite = true }
                    prevSpace = true
                } else if b <= 0x1F {
                    needsRewrite = true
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
            if v == 0x20 {
                if prev { return slowCollapseWhitespace(text) }
                prev = true
            } else if v <= 0x1F || v == 0x00A0 || (v >= 0x2000 && scalar.properties.isWhitespace) {
                return slowCollapseWhitespace(text)
            } else {
                prev = false
            }
        }
        return prev ? slowCollapseWhitespace(text) : text
    }

    private static func slowCollapseWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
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
            guard b >= 0x30 && b <= 0x39 else { return nil }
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
        while i < end && digits < 2 && buf[i] >= 0x30 && buf[i] <= 0x39 {
            value = value * 10 + Int(buf[i] - 0x30)
            i += 1
            digits += 1
        }
        if i < end && buf[i] >= 0x30 && buf[i] <= 0x39 { return nil }
        return digits == 0 ? (zeros > 0 ? 0 : nil) : value
    }

    static func rx(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    final class BoundedRegexCache: @unchecked Sendable {
        private struct Key: Hashable {
            let pattern: String
            let optionsRaw: UInt
        }
        private let lock = UnfairLock()
        private var store: [Key: NSRegularExpression] = [:]
        private let maxEntries: Int

        init(maxEntries: Int = 256) { self.maxEntries = maxEntries }

        func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
            let key = Key(pattern: pattern, optionsRaw: options.rawValue)
            if let hit = lock.withLock({ store[key] }) { return hit }
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            return lock.withLock {
                if let existing = store[key] { return existing }
                if store.count >= maxEntries { store.removeAll(keepingCapacity: true) }
                store[key] = compiled
                return compiled
            }
        }
    }

    static let regexCache = BoundedRegexCache(maxEntries: 256)

    @inline(__always)
    static func firstMatch(_ regex: NSRegularExpression?, in text: String) -> NSTextCheckingResult? {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    @inline(__always)
    static func matches(_ regex: NSRegularExpression?, in text: String) -> [NSTextCheckingResult] {
        regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
    }

    static func firstCapture(_ regex: NSRegularExpression?, in text: String, group: Int = 1) -> String? {
        guard let m = firstMatch(regex, in: text), m.numberOfRanges > group,
              let r = Range(m.range(at: group), in: text)
        else { return nil }
        return String(text[r])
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

    @inline(__always)
    static func clampedBand(_ value: Double?) -> Double? {
        value.flatMap { ($0.isFinite && (0.0...9.0).contains($0)) ? $0 : nil }
    }

    static func decStr<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K, default fallback: String = "") -> String {
        (try? c.decodeIfPresent(String.self, forKey: key)) ?? fallback
    }

    static func decOptStr<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String? {
        try? c.decodeIfPresent(String.self, forKey: key)
    }

    static func decLossyFallback<T: Decodable, K: CodingKey, L: CodingKey>(
        _ type: T.Type, _ c: KeyedDecodingContainer<K>, _ key: K, _ decoder: Decoder, fallback: L
    ) -> [T] {
        let primary = c.decodeLossyArrayIfPresent(type, forKey: key)
        if !primary.isEmpty { return primary }
        return (try? decoder.container(keyedBy: L.self))?.decodeLossyArrayIfPresent(type, forKey: fallback) ?? []
    }

    static func decodeNonEmptyPayload<T: Decodable>(_ type: T.Type, from json: String, isValid: (T) -> Bool) -> T? {
        let trimmed = trimWS(json)
        guard !trimmed.isEmpty, trimmed != "{}", let data = trimmed.data(using: .utf8),
              let decoded = try? LenientJSON.decoder.decode(type, from: data), isValid(decoded)
        else { return nil }
        return decoded
    }

    static func encodeSortedJSON<T: Encodable>(_ value: T) -> String {
        (try? LenientJSON.sortedEncoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func resolveValidatedJSONObject<T: Encodable>(
        payload: T?, isEmpty: (T) -> Bool, rawJSON: String?, fieldName: String
    ) throws -> String? {
        if let payload { return isEmpty(payload) ? "{}" : encodeSortedJSON(payload) }
        guard let raw = rawJSON else { return nil }
        let trimmed = trimWS(raw)
        let normalized = trimmed.isEmpty ? "{}" : trimmed
        guard let data = normalized.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              parsed is [String: Any]
        else { throw DatabaseError.invalidData("\(fieldName) must be a valid JSON object.") }
        return normalized
    }

    static func wordSet(_ spaceSeparated: String) -> Set<String> {
        Set(spaceSeparated.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    }
}
