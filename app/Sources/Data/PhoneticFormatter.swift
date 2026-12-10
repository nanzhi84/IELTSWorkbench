import Foundation

/// Preferred English accent for IELTS pronunciation playback and bilingual dictionary IPA selection.
public enum ClipSpeechAccent: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case british = "en-GB"
    case american = "en-US"
    case australian = "en-AU"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .british: return "英音"
        case .american: return "美音"
        case .australian: return "澳音"
        }
    }
    public var menuTitle: String {
        switch self {
        case .british: return "英音 (UK)"
        case .american: return "美音 (US)"
        case .australian: return "澳音 (AU)"
        }
    }
}

/// Pure offline parser and normalizer for pronunciation strings from macOS `DCSCopyTextDefinition`.
public enum PhoneticFormatter {
    public struct ParsedPronunciation: Codable, Equatable, Hashable, Sendable {
        public let ipa: String
        public let headword: String
        public let sourceNotation: String

        private enum CodingKeys: String, CodingKey {
            case ipa, headword
            case sourceNotation = "source_notation"
        }
    }

    private static let breSlashIPARegex = DataDomainUtil.rx(#"BrE\s*/([^/\n]{1,64})/"#)
    private static let nameSlashIPARegex = DataDomainUtil.rx(#"NAmE\s*/([^/\n]{1,64})/"#)
    private static let firstSlashIPARegex = DataDomainUtil.rx(#"/([^/\n]{1,64})/"#)
    private static let headwordTrimSet = CharacterSet(charactersIn: "·•1234567890,;")
    private static let slashPipeTrimSet = CharacterSet(charactersIn: "/|")
    private static let regionPrefixes = ["US ", "UK ", "Brit. ", "N. Amer. ", "also "]
    private static let noadDiacritics: Set<Unicode.Scalar> = ["ā", "ē", "ī", "ō", "ä", "ô"]
    private static let exclusiveIPAScalars: Set<Unicode.Scalar> = [
        "ɪ", "ɛ", "æ", "ʌ", "ɒ", "ɔ", "ʊ", "ɑ", "ɜ", "ʃ", "ʒ", "θ", "ð", "ŋ", "ː", "ɡ", "ɾ", "ɫ",
    ]
    private static let noadMarkers = ["SH", "TH", "CH", "ZH", "NG", "T\u{035F}H", "o\u{035E}o", "o\u{035D}o"]
    private static let noadVowelScalars: Set<Unicode.Scalar> = ["a", "e", "i", "o", "u", "ə", "ā", "ä", "ē", "ī", "ō", "ô"]
    private static let noadDigraphIPA: [String: (ipa: String, clearsStress: Bool)] = [
        "TH": ("θ", false), "SH": ("ʃ", false), "ZH": ("ʒ", false), "CH": ("tʃ", false),
        "NG": ("ŋ", false), "KH": ("x", false), "HW": ("hw", false), "ou": ("aʊ", true), "oi": ("ɔɪ", true),
    ]
    private static let noadSingleIPA: [Unicode.Scalar: (ipa: String, clearsStress: Bool)] = [
        "ā": ("eɪ", true), "ä": ("ɑː", true), "ī": ("aɪ", true), "ō": ("oʊ", true), "ô": ("ɔː", true),
        "a": ("æ", true), "e": ("ɛ", true), "i": ("ɪ", true), "j": ("dʒ", false), "y": ("j", false),
    ]

    public static func extractStandardIPA(
        fromDefinition definition: String, queriedTerm: String, preferredAccent: ClipSpeechAccent = .british
    ) -> ParsedPronunciation? {
        guard let startIdx = definition.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) else { return nil }
        let rawSlice = definition[startIdx...].prefix(400)
        var precomposed = String(rawSlice).precomposedStringWithCanonicalMapping
        if precomposed.utf8.contains(0x0D) { precomposed = precomposed.replacingOccurrences(of: "\r\n", with: "\n") }
        let trimmed = rawSlice.endIndex == definition.endIndex ? DataDomainUtil.trimWS(precomposed) : precomposed
        guard !trimmed.isEmpty else { return nil }

        let header = trimmed.count <= 280 ? trimmed : String(trimmed.prefix(280))
        let headword = extractHeadword(from: header)
        let cleanQuery = DataDomainUtil.trimWS(queriedTerm).lowercased()

        if let bilingualIPA = extractBilingualSlashIPA(from: header, preferredAccent: preferredAccent) {
            return ParsedPronunciation(ipa: formatAsSlashIPA(bilingualIPA), headword: headword, sourceNotation: "ipa")
        }
        if !cleanQuery.isEmpty, !headword.isEmpty, cleanQuery != headword.lowercased(),
           let raw = extractInflectedPipePronunciation(for: cleanQuery, in: header),
           let formatted = normalizeRawPronunciation(raw)
        { return ParsedPronunciation(ipa: formatted.ipa, headword: headword, sourceNotation: formatted.notation) }
        if let raw = extractPrimaryPipePronunciation(from: header) ?? extractFirstSlashIPA(from: header),
           let formatted = normalizeRawPronunciation(raw)
        { return ParsedPronunciation(ipa: formatted.ipa, headword: headword, sourceNotation: formatted.notation) }
        return nil
    }

    // MARK: - Internal Shared IPA Helpers (Used by LocalDictionaryFormatter)

    internal static func isAlreadyStandardIPA(_ raw: String) -> Bool {
        !noadMarkers.contains(where: raw.contains)
            && !raw.unicodeScalars.contains(where: noadDiacritics.contains)
            && raw.unicodeScalars.contains(where: exclusiveIPAScalars.contains)
    }

    internal static func normalizeOxfordPipePronunciation(_ raw: String) -> String? {
        var primary = DataDomainUtil.trimWS(raw)
        if let idx = primary.firstIndex(where: { $0 == "," || $0 == ";" }) { primary = DataDomainUtil.trimWS(String(primary[..<idx])) }
        guard !primary.isEmpty, primary.count <= 64 else { return nil }
        let inner = isAlreadyStandardIPA(primary) ? primary : convertNOADToIPA(primary)
        return inner.isEmpty ? nil : formatAsSlashIPA(inner)
    }

    // MARK: - Definition Header Extractors

    private static func extractHeadword(from header: String) -> String {
        var cut = header.firstIndex(where: \.isNewline).map { header[..<$0] } ?? header[...]
        if let idx = cut.firstIndex(of: "|") ?? cut.firstIndex(of: "/") { cut = cut[..<idx] }
        return cut.split(whereSeparator: \.isWhitespace).first.map { String($0).trimmingCharacters(in: headwordTrimSet) } ?? ""
    }

    private static func extractBilingualSlashIPA(from header: String, preferredAccent: ClipSpeechAccent) -> String? {
        guard header.utf8.contains(0x2F), header.contains("BrE") || header.contains("NAmE") else { return nil }
        let ordered = preferredAccent == .american ? [nameSlashIPARegex, breSlashIPARegex] : [breSlashIPARegex, nameSlashIPARegex]
        for regex in ordered {
            if let captured = DataDomainUtil.firstCapture(regex, in: header) {
                let candidate = extractPrimaryVariant(from: captured)
                if looksLikePronunciation(candidate) { return candidate }
            }
        }
        return nil
    }

    private static func isRegexWordChar(_ ch: Character) -> Bool { ch == "_" || ch.isLetter || ch.isNumber }

    private static func extractInflectedPipePronunciation(for queryLower: String, in header: String) -> String? {
        guard !queryLower.isEmpty, header.utf8.contains(0x7C) else { return nil }
        let startsWord = queryLower.first.map(isRegexWordChar) ?? false
        let endsWord = queryLower.last.map(isRegexWordChar) ?? false
        func skipWS(_ idx: inout String.Index) {
            while idx < header.endIndex && (header[idx].isWhitespace || header[idx].isNewline) { idx = header.index(after: idx) }
        }
        var searchStart = header.startIndex
        while searchStart < header.endIndex,
              let r = header.range(of: queryLower, options: [.caseInsensitive], range: searchStart..<header.endIndex)
        {
            let beforeOK = r.lowerBound > header.startIndex
                ? (isRegexWordChar(header[header.index(before: r.lowerBound)]) != startsWord) : startsWord
            let afterOK = r.upperBound < header.endIndex ? (isRegexWordChar(header[r.upperBound]) != endsWord) : endsWord
            if beforeOK && afterOK {
                var c = r.upperBound
                skipWS(&c)
                if c < header.endIndex && header[c] == "|" {
                    c = header.index(after: c)
                    skipWS(&c)
                    let sliceStart = c
                    var count = 0
                    while c < header.endIndex && count <= 80 && header[c] != "|" && header[c] != "\n" && header[c] != "\r" {
                        c = header.index(after: c)
                        count += 1
                    }
                    if c < header.endIndex && header[c] == "|" && (1...80).contains(count) {
                        let cand = extractPrimaryVariant(from: String(header[sliceStart..<c]))
                        if looksLikePronunciation(cand) { return cand }
                    }
                }
            }
            guard r.lowerBound < header.endIndex else { break }
            searchStart = header.index(after: r.lowerBound)
        }
        return nil
    }

    private static func extractPrimaryPipePronunciation(from header: String) -> String? {
        guard header.utf8.contains(0x7C) else { return nil }
        var prefix = header.prefix(120)
        if let stop = prefix.firstIndex(where: { $0 == ":" || $0 == "•" || $0 == "\n" }) { prefix = prefix[..<stop] }
        guard let firstBar = prefix.firstIndex(of: "|") else { return nil }
        let after = prefix.index(after: firstBar)
        guard after < prefix.endIndex, let secondBar = prefix[after...].firstIndex(of: "|") else { return nil }
        let cand = extractPrimaryVariant(from: String(prefix[after..<secondBar]))
        return looksLikePronunciation(cand) ? cand : nil
    }

    private static func extractFirstSlashIPA(from header: String) -> String? {
        guard header.utf8.contains(0x2F),
              let captured = DataDomainUtil.firstCapture(firstSlashIPARegex, in: String(header.prefix(140)))
        else { return nil }
        let cand = extractPrimaryVariant(from: captured)
        return looksLikePronunciation(cand) ? cand : nil
    }

    private static func extractPrimaryVariant(from raw: String) -> String {
        var cleaned = DataDomainUtil.trimWS(raw)
        if let idx = cleaned.firstIndex(where: { $0 == "," || $0 == ";" }) { cleaned = String(cleaned[..<idx]) }
        for p in regionPrefixes where cleaned.hasPrefix(p) { cleaned = String(cleaned.dropFirst(p.count)) }
        return DataDomainUtil.trimWS(cleaned)
    }

    private static func looksLikePronunciation(_ text: String) -> Bool {
        let t = DataDomainUtil.trimWS(text)
        return !t.isEmpty && t.count <= 48 && t.split(whereSeparator: \.isWhitespace).count <= 3
            && !t.contains(where: { $0 == "." || $0 == ":" || $0 == "?" || $0 == "!" })
            && t.unicodeScalars.contains(where: CharacterSet.letters.contains)
    }

    // MARK: - IPA Normalization & NOAD Conversion

    private static func normalizeRawPronunciation(_ raw: String) -> (ipa: String, notation: String)? {
        let primary = extractPrimaryVariant(from: raw)
        guard !primary.isEmpty else { return nil }
        if isAlreadyStandardIPA(primary) { return (formatAsSlashIPA(primary), "ipa") }
        let converted = convertNOADToIPA(primary)
        return converted.isEmpty ? nil : (formatAsSlashIPA(converted), "noad_to_ipa")
    }

    private static func formatAsSlashIPA(_ inner: String) -> String {
        "/\(DataDomainUtil.trimWS(DataDomainUtil.trimWS(inner).trimmingCharacters(in: slashPipeTrimSet)))/"
    }

    private static func convertNOADToIPA(_ raw: String) -> String {
        let primary = extractPrimaryVariant(from: raw).precomposedStringWithCanonicalMapping
        guard !primary.isEmpty else { return "" }
        return primary.split(separator: " ", omittingEmptySubsequences: true)
            .map { convertNOADWordToIPA(String($0)) }.joined(separator: " ")
    }

    private static func convertNOADWordToIPA(_ word: String) -> String {
        let scalars = Array(word.unicodeScalars)
        let count = scalars.count
        guard count > 0 else { return "" }
        var stressPending = !scalars.contains("ˈ") && !scalars.contains("ˌ") && countNOADVowelNuclei(scalars) <= 1
        var out = ""
        out.reserveCapacity(count * 2)
        var i = 0
        while i < count {
            let s = scalars[i]
            if s == "ˈ" || s == "ˌ" {
                out.unicodeScalars.append(s)
                stressPending = true
                i += 1
                continue
            }
            if i + 2 < count, let tri: (String, Bool) = (s == "T" && scalars[i + 1].value == 0x035F && scalars[i + 2] == "H")
                ? ("ð", false)
                : (s == "o" && scalars[i + 2] == "o" && scalars[i + 1].value == 0x035E)
                ? ("uː", true)
                : (s == "o" && scalars[i + 2] == "o" && scalars[i + 1].value == 0x035D)
                ? ("ʊ", true) : nil
            {
                out += tri.0
                if tri.1 { stressPending = false }
                i += 3
                continue
            }
            if i + 1 < count {
                let next = scalars[i + 1]
                if s == "ə" && next == "r" {
                    out += stressPending ? "ɜːr" : "ər"
                    stressPending = false
                    i += 2
                    continue
                }
                if let m = noadDigraphIPA["\(s)\(next)"] {
                    out += m.ipa
                    if m.clearsStress { stressPending = false }
                    i += 2
                    continue
                }
            }
            if s == "ē" {
                out += (!stressPending && i == count - 1) ? "i" : "iː"
                stressPending = false
            } else if s == "ə" {
                out += stressPending ? "ʌ" : "ə"
                stressPending = false
            } else if let m = noadSingleIPA[s] {
                out += m.ipa
                if m.clearsStress { stressPending = false }
            } else {
                out.unicodeScalars.append(s)
            }
            i += 1
        }
        return out
    }

    private static func countNOADVowelNuclei(_ scalars: [Unicode.Scalar]) -> Int {
        var nuclei = 0
        var i = 0
        let n = scalars.count
        while i < n {
            let s = scalars[i]
            if i + 2 < n && s == "o" && scalars[i + 2] == "o" && (scalars[i + 1].value == 0x035E || scalars[i + 1].value == 0x035D) {
                nuclei += 1
                i += 3
            } else if i + 1 < n && s == "o" && (scalars[i + 1] == "u" || scalars[i + 1] == "i") {
                nuclei += 1
                i += 2
            } else {
                if noadVowelScalars.contains(s) { nuclei += 1 }
                i += 1
            }
        }
        return nuclei
    }
}
