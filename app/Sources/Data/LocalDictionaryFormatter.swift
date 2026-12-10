import Foundation

public struct LocalDictionarySense: Codable, Equatable, Hashable, Sendable {
    public let marker: String?
    public let definition: String
    public internal(set) var examples: [String] = []
}

public struct LocalDictionarySection: Codable, Equatable, Hashable, Sendable {
    public let label: String?
    public internal(set) var pronunciation: String? = nil
    public internal(set) var grammarNote: String? = nil
    public let senses: [LocalDictionarySense]
    public internal(set) var isPromotedMatch: Bool = false

    private enum CodingKeys: String, CodingKey {
        case label, pronunciation, senses
        case grammarNote = "grammar_note"
        case isPromotedMatch = "is_promoted_match"
    }
}

public struct LocalDictionaryEntry: Codable, Equatable, Hashable, Sendable {
    public let queriedTerm: String
    public let headword: String
    public let pronunciation: String?
    public let format: String
    public let sections: [LocalDictionarySection]
    public let rawText: String

    private enum CodingKeys: String, CodingKey {
        case headword, pronunciation, format, sections
        case queriedTerm = "queried_term"
        case rawText = "raw_text"
    }
}

/// Pure, offline parser and formatter for plain-text definitions returned by macOS's local DictionaryServices.
public enum LocalDictionaryFormatter {
    private static let outerTrimCharacters = CharacterSet(charactersIn: "\"'“”‘’()[]{}.,;:!?—–-·•")
    private static let headwordTrimCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•,;"))
    private static let headwordTokenTrimSet = CharacterSet(charactersIn: "1234567890·•,;")
    private static let slashPipeSpaceTrimSet = CharacterSet(charactersIn: " /|")
    private static let grammarTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))

    private static let bilingualPOSAlt =
        #"intransitive verb|transitive verb|reflexive verb|linking verb|modal verb|auxiliary verb|phrasal verb"#
        + #"|adjective|adverb|noun|verb|preposition|conjunction|pronoun|determiner"#
        + #"|exclamation|interjection|abbreviation|prefix|suffix|idiom|phrase"#
    private static let oxfordPOSAlt =
        #"noun|verb|adjective|adverb|preposition|conjunction|pronoun|determiner"#
        + #"|exclamation|interjection|abbreviation|combining form|prefix|suffix"#

    private static let multiNewlineRegex = DataDomainUtil.rx(#"\n{3,}"#)
    private static let bilingualPipePronRegex = DataDomainUtil.rx(#"\|\s*((?:BrE|AmE|NAmE)\s+[^|\n]{1,120})\|"#)
    private static let bilingualSlashPronRegex = DataDomainUtil.rx(
        #"(?:BrE\s*/[^/\n]{1,64}/(?:\s*(?:,|·)?\s*(?:AmE|NAmE)\s*/[^/\n]{1,64}/)?"#
            + #"|(?:AmE|NAmE)\s*/[^/\n]{1,64}/(?:\s*(?:,|·)?\s*BrE\s*/[^/\n]{1,64}/)?)"#
    )
    private static let bilingualLetterSectionRegex = DataDomainUtil.rx(
        #"(?:^|(?<=[\s›»\)\]\.;；。]))([A-H])\.\s+(?=(?:\[[^\]]{1,80}\]\s*)?"#
            + #"(?:to\s+[A-Za-z][A-Za-z\s'\-]{0,40}?\s+)?(?:"# + bilingualPOSAlt + #")\b)"#
    )
    private static let bilingualLeadingPOSRegex = DataDomainUtil.rx(
        #"^(?:\[([^\]]{1,80})\]\s*)?(?:(to\s+[A-Za-z][A-Za-z\s'\-]{0,40}?)\s+)?("# + bilingualPOSAlt + #")\b"#
    )
    private static let bilingualBracketAfterPOSRegex = DataDomainUtil.rx(#"^\[([^\]]{1,80})\]\s*(?=[①-⑳])"#)
    private static let bilingualInflectionPrefixRegex = DataDomainUtil.rx(
        #"^((?:(?:present participle|past tense|past participle|plural|comparative"#
            + #"|superlative|third person singular|also)\b[^①-⑳▸(]{0,80})+(?=\s*[①-⑳▸(]|\s+[\u4E00-\u9FFF]))"#
    )
    private static let bilingualSlashTokenRegex = DataDomainUtil.rx(#"(BrE|AmE|NAmE)\s*/([^/\n]{1,64})/"#)
    private static let oxfordRegisterPipeRegex = DataDomainUtil.rx(
        #"^(formal|informal|archaic|literary|dated)\s+\|\s*([^|\n]{1,96}?)\s*\|"#
    )
    private static let oxfordMajorSectionRegex = DataDomainUtil.rx(
        #"(?:^|\s)(PHRASAL VERBS|PHRASES|DERIVATIVES|ORIGIN|USAGE|THE RIGHT WORD)\b"#
    )
    private static let oxfordGluedSyllablePOSRegex = DataDomainUtil.rx(
        #"^([A-Za-z][A-Za-z\-']*·[A-Za-z·\-']+?)"#
            + #"(adjective|adverb|noun|verb|preposition|conjunction|pronoun|determiner|exclamation|interjection|abbreviation)\b"#
    )
    private static let oxfordSyllabifiedTokenRegex = DataDomainUtil.rx(#"^([A-Za-z][A-Za-z\-']*·[A-Za-z·\-']+)\b"#)
    private static let oxfordPOSStartRegex = DataDomainUtil.rx(
        #"(?:^|(?<=[\.\)\|\?!”"’']))\s+(?:\([^)]{1,40}\)\s+)?("# + oxfordPOSAlt
            + #")\b(?=\s+(?:\||\[|\(|1\b|a\b|an\b|the\b|formal\b|informal\b|archaic\b|dated\b|literary\b|technical\b"#
            + #"|used\b|done\b|having\b|relating\b|denoting\b|make\b|give\b|settle\b|engage\b|consider\b|imbued\b"#
            + #"|present\b|agree\b|persistence\b|discourage\b|move\b|put\b|form\b|freely\b|an\b|in\b|of\b|to\b|[a-z]{2,}))"#
    )
    private static let oxfordNumberedSenseRegex = DataDomainUtil.rx(#"(?:^|(?<=[\.\?!\)\]\|\s]))(\d{1,2})\s+(?=(?:\[|\(|[a-zA-Z“"‘']))"#)
    private static let pipePronunciationRegex = DataDomainUtil.rx(#"\|\s*([^|\n]{1,96}?)\s*\|"#)
    private static let oxfordLeadingPOSRegex = DataDomainUtil.rx(#"^(?:\(([^)]{1,40})\)\s+)?("# + oxfordPOSAlt + #")\b"#)
    private static let oxfordGrammarNoteRegex = DataDomainUtil.rx(#"^(?:(?:\([^)]{1,90}\)|\[[^\]]{1,60}\])\s*,?\s*)+"#)

    private static let bilingualSinglePOSAll: [StaticString] = ["verb", "noun", "adjective", "adverb", "preposition", "exclamation"]
    private static let bilingualSinglePOSBasic: [StaticString] = ["verb", "noun", "adjective", "adverb"]
    private static let bilingualVerbModifiersAll: [StaticString] = [
        "intransitive", "transitive", "reflexive", "linking", "modal", "auxiliary",
    ]
    private static let bilingualVerbModifiersBasic: [StaticString] = ["intransitive", "transitive", "reflexive"]

    @inline(__always) private static func trim(_ s: Substring) -> String { DataDomainUtil.trimWS(String(s)) }
    @inline(__always) private static func trim(_ s: String) -> String { DataDomainUtil.trimWS(s) }

    @inline(__always)
    private static func utf8Range(_ s: Int, _ e: Int, in text: String) -> Range<String.Index> {
        text.utf8.index(text.utf8.startIndex, offsetBy: s)..<text.utf8.index(text.utf8.startIndex, offsetBy: e)
    }

    @inline(__always)
    private static func cap(_ m: NSTextCheckingResult, _ group: Int, in text: String) -> String? {
        guard group < m.numberOfRanges, m.range(at: group).location != NSNotFound,
              let r = Range(m.range(at: group), in: text)
        else { return nil }
        return trim(text[r])
    }

    @inline(__always)
    private static func isGuaranteedAlreadyNFC(_ text: String) -> Bool {
        if DataDomainUtil.isPureASCII(text) { return true }
        for s in text.unicodeScalars {
            let v = s.value
            if v <= 0x02FF || (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x2002 && v <= 0x206F)
                || (v >= 0x2460 && v <= 0x2473) || (v >= 0x25A0 && v <= 0x25FF)
                || (v >= 0x3000 && v <= 0x3029) || (v >= 0xFF01 && v <= 0xFF5E)
            { continue }
            return false
        }
        return true
    }

    @inline(__always)
    private static func forEachE2Marker(
        in text: String, maxChars: Int = Int.max, match: (UInt8, UInt8) -> Bool, visit: (String.Index, String.Index) -> Bool
    ) {
        let utf8 = text.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        var chars = 0
        while idx < end && chars < maxChars {
            let b0 = utf8[idx]
            if b0 == 0xE2 {
                let i1 = utf8.index(after: idx)
                if i1 < end {
                    let i2 = utf8.index(after: i1)
                    if i2 < end, match(utf8[i1], utf8[i2]) {
                        let next = utf8.index(after: i2)
                        if !visit(idx, next) { return }
                        idx = next
                        chars += 1
                        continue
                    }
                }
            }
            if (b0 & 0xC0) != 0x80 { chars += 1 }
            idx = utf8.index(after: idx)
        }
    }

    private static func sliceByMarkers(
        in text: String, markers: [(label: String?, range: Range<String.Index>)], includePreamble: Bool
    ) -> [(label: String?, content: String)] {
        guard !markers.isEmpty else { return [(nil, text)] }
        var out: [(String?, String)] = []
        out.reserveCapacity(markers.count + 1)
        if includePreamble && markers[0].range.lowerBound > text.startIndex {
            let lead = trim(text[..<markers[0].range.lowerBound])
            if !lead.isEmpty { out.append((nil, lead)) }
        }
        for i in 0..<markers.count {
            let end = (i + 1 < markers.count) ? markers[i + 1].range.lowerBound : text.endIndex
            let slice = trim(text[markers[i].range.upperBound..<end])
            if !slice.isEmpty { out.append((markers[i].label, slice)) }
        }
        return out
    }

    // MARK: - Query & URL Normalization

    public static func normalizeQuery(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw
        if s.utf8.contains(0xE2) { s = s.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'") }
        if s.utf8.contains(0x0D) || s.utf8.contains(0x0A) {
            s = s.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        return trim(trim(collapseInlineSpaces(s, collapseNewlines: false)).trimmingCharacters(in: outerTrimCharacters))
    }

    public static func fallbackQueryCandidates(for normalizedTerm: String) -> [String] {
        guard !normalizedTerm.isEmpty else { return [] }
        var out: [String] = []
        var seen: Set<String> = [normalizedTerm.lowercased()]
        func add(_ raw: String) {
            let c = normalizeQuery(raw)
            if !c.isEmpty, seen.insert(c.lowercased()).inserted { out.append(c) }
        }
        if normalizedTerm.lowercased().hasSuffix("'s"), normalizedTerm.count > 2 {
            add(String(normalizedTerm.dropLast(2)))
        } else if normalizedTerm.hasSuffix("'"), normalizedTerm.count > 1 {
            add(String(normalizedTerm.dropLast()))
        }
        let words = normalizedTerm.split(whereSeparator: \.isWhitespace)
        if words.count == 1, normalizedTerm.contains("-") {
            add(normalizedTerm.replacingOccurrences(of: "-", with: " "))
        } else if words.count == 2 {
            add(words.joined(separator: "-"))
            add(words.joined())
        }
        return out
    }

    public static func dictionaryAppURL(for term: String) -> URL? {
        let cleaned = normalizeQuery(term)
        guard !cleaned.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%\\")
        guard let encoded = cleaned.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else { return nil }
        return URL(string: "dict://\(encoded)")
    }

    public static func extractTermFromLookupMenuTitle(_ title: String) -> String? {
        for (openCh, closeCh) in [("\u{201C}", "\u{201D}"), ("\"", "\""), ("「", "」")] as [(Character, Character)] {
            guard let o = title.firstIndex(of: openCh) else { continue }
            let after = title.index(after: o)
            guard after < title.endIndex, let c = title[after...].lastIndex(of: closeCh), c > after else { continue }
            let cand = normalizeQuery(String(title[after..<c]))
            if !cand.isEmpty { return cand }
        }
        return nil
    }

    // MARK: - Main Parser Entry Point

    public static func parse(
        definition: String, queriedTerm: String, preferredAccent: ClipSpeechAccent = .british
    ) -> LocalDictionaryEntry? {
        var norm = definition
        if norm.utf8.contains(0x0D) {
            norm = norm.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        let raw = trim(isGuaranteedAlreadyNFC(norm) ? norm : norm.precomposedStringWithCanonicalMapping)
        guard !raw.isEmpty else { return nil }
        let query = normalizeQuery(queriedTerm)
        if isOxfordBilingualFormat(raw), let e = parseOxfordBilingual(raw: raw, queriedTerm: query, preferredAccent: preferredAccent) {
            return e
        }
        if isOxfordEnglishFormat(raw), let e = parseOxfordEnglish(raw: raw, queriedTerm: query, preferredAccent: preferredAccent) {
            return e
        }
        return parseGenericFallback(raw: raw, queriedTerm: query, preferredAccent: preferredAccent)
    }

    // MARK: - Format Detection

    private static func isOxfordBilingualFormat(_ text: String) -> Bool {
        var foundE2 = false
        forEachE2Marker(
            in: text, maxChars: 1200,
            match: { ($0 == 0x96 && $1 == 0xB8) || ($0 == 0x91 && (0xA0...0xB3).contains($1)) }
        ) { _, _ in
            foundE2 = true
            return false
        }
        if foundE2 { return true }
        let sample = String(text.prefix(1200))
        return DataDomainUtil.firstMatch(bilingualPipePronRegex, in: sample) != nil
            || DataDomainUtil.firstMatch(bilingualSlashPronRegex, in: sample) != nil
            || DataDomainUtil.firstMatch(bilingualLetterSectionRegex, in: sample) != nil
    }

    private static func isOxfordEnglishFormat(_ text: String) -> Bool {
        let sample = String(text.prefix(1600))
        let afterFirst = sample.firstIndex(where: \.isWhitespace).map { trim(sample[$0...]) } ?? ""
        return DataDomainUtil.firstMatch(oxfordGluedSyllablePOSRegex, in: afterFirst) != nil
            || DataDomainUtil.firstMatch(oxfordMajorSectionRegex, in: text) != nil
            || (sample.contains("|") && (sample.contains("•") || DataDomainUtil.firstMatch(oxfordPOSStartRegex, in: sample) != nil))
            || DataDomainUtil.firstMatch(pipePronunciationRegex, in: String(sample.prefix(160))) != nil
    }

    private static func makeEntry(
        query: String, headword: String, pronunciation: String?, format: String, sections: [LocalDictionarySection], raw: String
    ) -> LocalDictionaryEntry {
        let hw = headword.isEmpty ? query : headword
        return LocalDictionaryEntry(
            queriedTerm: query.isEmpty ? hw : query, headword: hw, pronunciation: pronunciation,
            format: format, sections: sections, rawText: raw
        )
    }

    // MARK: - Oxford Simplified Chinese–English Parser

    private static func parseOxfordBilingual(raw: String, queriedTerm: String, preferredAccent: ClipSpeechAccent) -> LocalDictionaryEntry? {
        let line = collapseInlineSpaces(raw, collapseNewlines: true)
        guard !line.isEmpty else { return nil }
        let baseHeadword = extractBilingualHeadword(from: line)

        if queriedTerm.split(whereSeparator: \.isWhitespace).count >= 2, line.utf8.count > 900, line.count > 900,
           baseHeadword.caseInsensitiveCompare(queriedTerm) != .orderedSame,
           let slice = extractBilingualPhrasalSlice(
               from: line, phrase: queriedTerm, baseHeadword: baseHeadword, preferredAccent: preferredAccent
           )
        {
            let sections = parseBilingualSections(body: slice.body, preferredAccent: preferredAccent, isPromotedMatch: true)
            if !sections.isEmpty {
                return makeEntry(query: queriedTerm, headword: slice.headword, pronunciation: slice.pronunciation,
                                 format: "oxford_bilingual", sections: sections, raw: raw)
            }
        }

        let (headword, entryPron, bodyAfterHeader) = splitBilingualHeader(from: line, preferredAccent: preferredAccent)
        var sections = parseBilingualSections(body: bodyAfterHeader, preferredAccent: preferredAccent, isPromotedMatch: false)
        var headerPron = entryPron
        if headerPron == nil {
            let prons = sections.compactMap(\.pronunciation)
            if let first = prons.first, sections.count == 1 || Set(prons).count == 1 {
                headerPron = first
                for idx in sections.indices { sections[idx].pronunciation = nil }
            }
        }
        guard !sections.isEmpty else { return nil }
        return makeEntry(query: queriedTerm, headword: headword, pronunciation: headerPron,
                         format: "oxford_bilingual", sections: sections, raw: raw)
    }

    private static func extractBilingualHeadword(from text: String) -> String {
        let prefix = text.prefix(120)
        var cut = prefix.firstIndex(of: "|").map { String(prefix[..<$0]) } ?? String(prefix)
        for (byte, rx) in [(UInt8(0x2E), bilingualLetterSectionRegex), (UInt8(0x2F), bilingualSlashPronRegex)] {
            if cut.utf8.contains(byte), let m = DataDomainUtil.firstMatch(rx, in: cut), let r = Range(m.range, in: cut) {
                cut = String(cut[..<r.lowerBound])
            }
        }
        let t = trim(cut)
        return t.split(whereSeparator: \.isWhitespace).first.map { String($0).trimmingCharacters(in: headwordTokenTrimSet) } ?? t
    }

    @inline(__always)
    private static func isWordBoundaryAt(_ buf: UnsafeBufferPointer<UInt8>, index: Int) -> Bool {
        guard index < buf.count else { return true }
        let b = buf[index]
        return b < 0x80 ? !(DataDomainUtil.isASCIIAlnum(b) || b == 0x5F) : (b == 0xE2 || b == 0xC2 || b == 0xE3 || b == 0xEF)
    }

    @inline(__always)
    private static func matchLowerBytes(_ buf: UnsafeBufferPointer<UInt8>, at start: Int, needle: [UInt8]) -> Bool {
        for k in 1..<needle.count where DataDomainUtil.lowerASCII(buf[start + k]) != needle[k] { return false }
        return true
    }

    @inline(__always)
    private static func isASCIIPreBoundary(_ b: UInt8) -> Bool {
        DataDomainUtil.isASCIIWhitespace(b) || b == 0x2E || b == 0x3F || b == 0x21 || b == 0x29
    }

    private static func isBilingualBoundaryBefore(_ buf: UnsafeBufferPointer<UInt8>, index: Int, allowStart: Bool) -> Bool {
        if index == 0 { return allowStart }
        let prev = buf[index - 1]
        if prev < 0x80 { return isASCIIPreBoundary(prev) }
        if index >= 2 && (buf[index - 2] & 0xE0) == 0xC0 { return buf[index - 2] == 0xC2 && (prev == 0xA0 || prev == 0xBB) }
        if index >= 3 && (buf[index - 3] & 0xF0) == 0xE0 {
            let v = (UInt32(buf[index - 3] & 0x0F) << 12) | (UInt32(buf[index - 2] & 0x3F) << 6) | UInt32(prev & 0x3F)
            return (0x4E00...0x9FFF).contains(v) || v == 0x3002 || v == 0xFF01 || v == 0xFF1F || v == 0xFF1B || v == 0x203A || v == 0x3000
        }
        return false
    }

    private static func hasBilingualEntryFollow(_ buf: UnsafeBufferPointer<UInt8>, from start: Int, includePipeAndExtraPOS: Bool) -> Bool {
        let n = buf.count
        var p = start
        while p < n && DataDomainUtil.isASCIIWhitespace(buf[p]) { p += 1 }
        guard p > start, p < n else { return false }
        let b0 = buf[p]
        if ((b0 == 0x41 || b0 == 0x61) && p + 1 < n && buf[p + 1] == 0x2E) || b0 == 0x5B
            || (b0 == 0xE2 && p + 2 < n && buf[p + 1] == 0x91 && buf[p + 2] == 0xA0)
        { return true }
        if includePipeAndExtraPOS && b0 == 0x7C {
            var q = p + 1
            while q < n && (buf[q] == 0x20 || buf[q] == 0x09) { q += 1 }
            if DataDomainUtil.matchASCIIWord(buf, at: q, lower: "bre")
                || DataDomainUtil.matchASCIIWord(buf, at: q, lower: "ame")
                || DataDomainUtil.matchASCIIWord(buf, at: q, lower: "name")
            { return true }
        }
        for kw in (includePipeAndExtraPOS ? bilingualSinglePOSAll : bilingualSinglePOSBasic) {
            if DataDomainUtil.matchASCIIWord(buf, at: p, lower: kw), isWordBoundaryAt(buf, index: p + kw.utf8CodeUnitCount) { return true }
        }
        for mod in (includePipeAndExtraPOS ? bilingualVerbModifiersAll : bilingualVerbModifiersBasic) {
            if DataDomainUtil.matchASCIIWord(buf, at: p, lower: mod) {
                var q = p + mod.utf8CodeUnitCount
                let afterMod = q
                while q < n && (buf[q] == 0x20 || buf[q] == 0x09) { q += 1 }
                if q > afterMod, DataDomainUtil.matchASCIIWord(buf, at: q, lower: "verb"),
                   isWordBoundaryAt(buf, index: q + 4)
                { return true }
            }
        }
        return false
    }

    private static func hasDisallowedPhrasalLookbehind(_ buf: UnsafeBufferPointer<UInt8>, matchStart: Int, minOffset: Int) -> Bool {
        var pos = matchStart
        var chars = 0
        while pos > minOffset && chars < 16 {
            pos -= 1
            while pos > minOffset && (buf[pos] & 0xC0) == 0x80 { pos -= 1 }
            chars += 1
        }
        for i in pos..<matchStart {
            let b = buf[i]
            if b == 0x5B || (b == 0xE2 && i + 2 < matchStart && buf[i + 1] == 0x96 && buf[i + 2] == 0xB8)
                || ((b == 0x74 || b == 0x54) && i + 2 < matchStart && (buf[i + 1] == 0x6F || buf[i + 1] == 0x4F) && buf[i + 2] == 0x20)
            { return true }
        }
        return false
    }

    @inline(__always)
    private static func findFirstASCIIPhrase(
        in buf: UnsafeBufferPointer<UInt8>, needleLower: [UInt8],
        validBefore: (UnsafeBufferPointer<UInt8>, Int) -> Bool,
        validAfter: (UnsafeBufferPointer<UInt8>, Int) -> Bool
    ) -> (Int, Int)? {
        let pLen = needleLower.count
        let n = buf.count
        guard pLen > 0, n >= pLen else { return nil }
        let p0 = needleLower[0]
        let limit = n - pLen
        var i = 0
        while i <= limit {
            let b = buf[i]
            let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
            if lb == p0 && validBefore(buf, i) && matchLowerBytes(buf, at: i, needle: needleLower) && validAfter(buf, i + pLen) {
                return (i, i + pLen)
            }
            i += 1
        }
        return nil
    }

    private static func stripLeadingPipePronunciation(
        from text: inout String, regex: NSRegularExpression?, prefixLimit: Int, format: (String) -> String?
    ) -> String? {
        guard text.hasPrefix("|"),
              let m = DataDomainUtil.firstMatch(regex, in: String(text.prefix(prefixLimit))), m.range.location == 0,
              let fullR = Range(m.range, in: text), let inner = cap(m, 1, in: text)
        else { return nil }
        text = trim(text[fullR.upperBound...])
        return format(inner)
    }

    private static func extractBilingualPhrasalSlice(
        from text: String, phrase: String, baseHeadword: String, preferredAccent: ClipSpeechAccent
    ) -> (headword: String, pronunciation: String?, body: String)? {
        let cleanPhrase = trim(collapseInlineSpaces(phrase, collapseNewlines: false))
        guard !cleanPhrase.isEmpty else { return nil }
        let cleanBase = trim(baseHeadword)
        let matchedHeadword: String
        var body: String

        if DataDomainUtil.isPureASCII(cleanPhrase) && (cleanBase.isEmpty || DataDomainUtil.isPureASCII(cleanBase)) {
            let phraseLower = Array(cleanPhrase.utf8).map(DataDomainUtil.lowerASCII)
            let baseLower = Array(cleanBase.utf8).map(DataDomainUtil.lowerASCII)
            let pLen = phraseLower.count
            let bLen = baseLower.count
            var work = text
            let offsets: (Int, Int, Int)? = work.withUTF8 { buf in
                guard let (pStart, pEnd) = findFirstASCIIPhrase(
                    in: buf, needleLower: phraseLower,
                    validBefore: { isBilingualBoundaryBefore($0, index: $1, allowStart: true) },
                    validAfter: { hasBilingualEntryFollow($0, from: $1, includePipeAndExtraPOS: true) }
                ) else { return nil }
                let n = buf.count
                var sliceEnd = n
                if bLen > 0 && pEnd + bLen < n {
                    let b0 = baseLower[0]
                    @inline(__always) func scanWord(from idx: Int) -> Int? {
                        var sp = idx
                        while sp < n && (buf[sp] == 0x20 || buf[sp] == 0x09) { sp += 1 }
                        guard sp > idx else { return nil }
                        var w = sp
                        while w < n && DataDomainUtil.isASCIILetter(buf[w]) && (w - sp) < 14 { w += 1 }
                        return (w - sp) >= 2 ? w : nil
                    }
                    var j = pEnd + 1
                    let bLimit = n - bLen
                    while j <= bLimit {
                        let bj = buf[j]
                        if ((bj >= 0x41 && bj <= 0x5A) ? (bj &+ 32) : bj) == b0
                            && isBilingualBoundaryBefore(buf, index: j, allowStart: false)
                            && matchLowerBytes(buf, at: j, needle: baseLower),
                           let w1 = scanWord(from: j + bLen)
                        {
                            let w2 = scanWord(from: w1)
                            let candEnd = w2.flatMap { hasBilingualEntryFollow(buf, from: $0, includePipeAndExtraPOS: false) ? $0 : nil }
                                ?? (hasBilingualEntryFollow(buf, from: w1, includePipeAndExtraPOS: false) ? w1 : -1)
                            if candEnd > j && !hasDisallowedPhrasalLookbehind(buf, matchStart: j, minOffset: pEnd) {
                                let same = (candEnd - j == pLen) && DataDomainUtil.lowerASCII(bj) == phraseLower[0]
                                    && matchLowerBytes(buf, at: j, needle: phraseLower)
                                if !same {
                                    sliceEnd = j
                                    break
                                }
                            }
                        }
                        j += 1
                    }
                }
                return (pStart, pEnd, sliceEnd)
            }
            guard let (ps, pe, se) = offsets else { return nil }
            matchedHeadword = trim(text[utf8Range(ps, pe, in: text)])
            body = trim(text[utf8Range(pe, se, in: text)])
        } else {
            let pat = #"(?:^|(?<=[\s\u4E00-\u9FFF。！？；\.\?\!›»\)]))("# + NSRegularExpression.escapedPattern(for: cleanPhrase)
                + #")(?=\s+(?:A\.|\[|①|\|\s*(?:BrE|AmE|NAmE)"#
                + #"|(?:intransitive|transitive|reflexive|linking|modal|auxiliary)\s+verb\b"#
                + #"|verb\b|noun\b|adjective\b|adverb\b|preposition\b|exclamation\b))"#
            guard let rx = DataDomainUtil.regexCache.regex(pat, options: [.caseInsensitive]),
                  let m = DataDomainUtil.firstMatch(rx, in: text), m.numberOfRanges > 1, let pr = Range(m.range(at: 1), in: text)
            else { return nil }
            matchedHeadword = trim(text[pr])
            var sliceEnd = text.endIndex
            if !cleanBase.isEmpty {
                let nextPat = #"(?<=[\s\u4E00-\u9FFF。！？；\.\?\!›»\)])"# + NSRegularExpression.escapedPattern(for: cleanBase)
                    + #"\s+[a-z]{2,14}(?:\s+[a-z]{2,14})?"#
                    + #"(?=\s+(?:A\.|\[|①|(?:intransitive|transitive|reflexive)\s+verb\b|verb\b|noun\b|adjective\b|adverb\b))"#
                for tm in DataDomainUtil.regexCache.regex(nextPat, options: [.caseInsensitive])?
                    .matches(in: text, range: NSRange(pr.upperBound..<text.endIndex, in: text)) ?? []
                {
                    guard let r = Range(tm.range, in: text) else { continue }
                    let lb = text.index(r.lowerBound, offsetBy: -16, limitedBy: pr.upperBound) ?? pr.upperBound
                    let before = text[lb..<r.lowerBound].lowercased()
                    if !before.contains("to ") && !before.contains("[") && !before.contains("▸")
                        && trim(text[r]).caseInsensitiveCompare(cleanPhrase) != .orderedSame
                    {
                        sliceEnd = r.lowerBound
                        break
                    }
                }
            }
            body = trim(text[pr.upperBound..<sliceEnd])
        }

        let pron = stripLeadingPipePronunciation(from: &body, regex: bilingualPipePronRegex, prefixLimit: 140) {
            formatBilingualPronunciation($0, preferredAccent: preferredAccent)
        }
        return body.isEmpty ? nil : (matchedHeadword, pron, body)
    }

    private static func splitBilingualHeader(
        from text: String, preferredAccent: ClipSpeechAccent
    ) -> (headword: String, pronunciation: String?, body: String) {
        let win = String(text.prefix(180))
        let letterM = DataDomainUtil.firstMatch(bilingualLetterSectionRegex, in: win)
        let pipeM = DataDomainUtil.firstMatch(bilingualPipePronRegex, in: win)
        let slashM = DataDomainUtil.firstMatch(bilingualSlashPronRegex, in: win)
        func splitAt(_ r: Range<String.Index>, pron: String?, keepMatch: Bool = false) -> (String, String?, String) {
            (cleanHeadwordDisplay(trim(text[..<r.lowerBound])), pron, trim(text[(keepMatch ? r.lowerBound : r.upperBound)...]))
        }
        if let letterM, pipeM.map({ letterM.range.location < $0.range.location }) ?? true,
           slashM.map({ letterM.range.location < $0.range.location }) ?? true, let r = Range(letterM.range, in: text)
        { return splitAt(r, pron: nil, keepMatch: true) }
        if let pipeM, let r = Range(pipeM.range, in: text), let inner = cap(pipeM, 1, in: text) {
            return splitAt(r, pron: formatBilingualPronunciation(inner, preferredAccent: preferredAccent))
        }
        if let slashM, let r = Range(slashM.range, in: text) {
            return splitAt(r, pron: formatBilingualSlashPronunciation(String(text[r]), preferredAccent: preferredAccent))
        }
        let hw = extractBilingualHeadword(from: text)
        if !hw.isEmpty, text.hasPrefix(hw) {
            let rest = trim(String(text.dropFirst(hw.count)))
            return (cleanHeadwordDisplay(hw), nil, rest.isEmpty ? text : rest)
        }
        return (hw, nil, text)
    }

    private static func parseBilingualSections(
        body: String, preferredAccent: ClipSpeechAccent, isPromotedMatch: Bool
    ) -> [LocalDictionarySection] {
        let t = trim(body)
        guard !t.isEmpty else { return [] }
        let markers: [(String?, Range<String.Index>)] = DataDomainUtil.matches(bilingualLetterSectionRegex, in: t).compactMap {
            Range($0.range, in: t).map { (nil, $0) }
        }
        return sliceByMarkers(in: t, markers: markers, includePreamble: true).compactMap {
            parseSingleBilingualSection(content: $0.content, preferredAccent: preferredAccent, isPromotedMatch: isPromotedMatch)
        }
    }

    private static func parseSingleBilingualSection(
        content: String, preferredAccent: ClipSpeechAccent, isPromotedMatch: Bool
    ) -> LocalDictionarySection? {
        var cursor = trim(content)
        guard !cursor.isEmpty else { return nil }
        var posLabel: String? = nil
        var grammarNotes: [String] = []
        if let m = DataDomainUtil.firstMatch(bilingualLeadingPOSRegex, in: cursor), let fullR = Range(m.range, in: cursor) {
            if let g1 = cap(m, 1, in: cursor) { grammarNotes.append("[\(g1)]") }
            if let g2 = cap(m, 2, in: cursor) { grammarNotes.append(g2) }
            if let g3 = cap(m, 3, in: cursor) { posLabel = g3 }
            cursor = trim(cursor[fullR.upperBound...])
        }
        let sectionPron = stripLeadingPipePronunciation(from: &cursor, regex: bilingualPipePronRegex, prefixLimit: 140) {
            formatBilingualPronunciation($0, preferredAccent: preferredAccent)
        }
        if cursor.utf8.first == 0x5B, let m = DataDomainUtil.firstMatch(bilingualBracketAfterPOSRegex, in: cursor),
           let fullR = Range(m.range, in: cursor), let g1 = cap(m, 1, in: cursor), !g1.isEmpty
        {
            grammarNotes.append("[\(g1)]")
            cursor = trim(cursor[fullR.upperBound...])
        }
        if let b0 = cursor.utf8.first, b0 == 0x70 || b0 == 0x63 || b0 == 0x73 || b0 == 0x74 || b0 == 0x61,
           let m = DataDomainUtil.firstMatch(bilingualInflectionPrefixRegex, in: cursor), let r = Range(m.range(at: 1), in: cursor)
        {
            let inf = trim(cursor[r])
            if !inf.isEmpty {
                grammarNotes.append(inf)
                cursor = trim(cursor[r.upperBound...])
            }
        }
        let senses = splitBilingualSenses(from: cursor)
        guard !senses.isEmpty else { return nil }
        return LocalDictionarySection(
            label: posLabel, pronunciation: sectionPron,
            grammarNote: grammarNotes.isEmpty ? nil : grammarNotes.joined(separator: " · "),
            senses: senses, isPromotedMatch: isPromotedMatch
        )
    }

    private static func splitBilingualSenses(from text: String) -> [LocalDictionarySense] {
        let t = trim(text)
        guard !t.isEmpty else { return [] }
        var markers: [(String?, Range<String.Index>)] = []
        forEachE2Marker(in: t, match: { $0 == 0x91 && (0xA0...0xB3).contains($1) }) { s, e in
            markers.append((String(t[s..<e]), s..<e))
            return true
        }
        return sliceByMarkers(in: t, markers: markers, includePreamble: true).compactMap { block in
            let (def, examples) = splitBilingualExamples(from: block.content)
            guard !def.isEmpty || !examples.isEmpty else { return nil }
            return LocalDictionarySense(marker: block.label, definition: def, examples: examples)
        }
    }

    private static func splitBilingualExamples(from chunk: String) -> (definition: String, examples: [String]) {
        guard chunk.utf8.contains(0xE2) else { return (formatBilingualSpacing(chunk), []) }
        var segStart = chunk.startIndex
        var firstSeg: String? = nil
        var examples: [String] = []
        forEachE2Marker(in: chunk, match: { $0 == 0x96 && $1 == 0xB8 }) { s, e in
            let piece = formatBilingualSpacing(String(chunk[segStart..<s]))
            if firstSeg == nil { firstSeg = piece } else if !piece.isEmpty { examples.append(piece) }
            segStart = e
            return true
        }
        guard let def = firstSeg else { return (formatBilingualSpacing(chunk), []) }
        let tail = formatBilingualSpacing(String(chunk[segStart...]))
        if !tail.isEmpty { examples.append(tail) }
        return (def, examples)
    }

    private static func formatBilingualSpacing(_ raw: String) -> String {
        let text = trim(collapseInlineSpaces(raw, collapseNewlines: false))
        return text.utf8.contains(0xE2)
            ? text.replacingOccurrences(of: "›(", with: "› (").replacingOccurrences(of: ")‹", with: ") ‹")
            : text
    }

    private static func formatBrEAmEPair(bre: String?, ame: String?, preferredAccent: ClipSpeechAccent) -> String? {
        if let bre, let ame {
            return bre == ame ? bre : (preferredAccent == .american ? "AmE \(ame) · BrE \(bre)" : "BrE \(bre) · AmE \(ame)")
        }
        return bre.map { "BrE \($0)" } ?? ame.map { "AmE \($0)" }
    }

    private static func formatBilingualPronunciation(_ inner: String, preferredAccent: ClipSpeechAccent) -> String? {
        let t = trim(collapseInlineSpaces(inner, collapseNewlines: false))
        guard !t.isEmpty else { return nil }
        var bre: String? = nil
        var ame: String? = nil
        for part in t.split(separator: ",", omittingEmptySubsequences: true) {
            let p = trim(part)
            for (pfx, isBrE) in [("BrE ", true), ("AmE ", false), ("NAmE ", false)] where p.hasPrefix(pfx) {
                let v = String(p.dropFirst(pfx.count)).trimmingCharacters(in: slashPipeSpaceTrimSet)
                if !v.isEmpty { if isBrE { bre = "/\(v)/" } else { ame = "/\(v)/" } }
            }
        }
        return formatBrEAmEPair(bre: bre, ame: ame, preferredAccent: preferredAccent)
            ?? "/\(t.trimmingCharacters(in: slashPipeSpaceTrimSet))/"
    }

    private static func formatBilingualSlashPronunciation(_ raw: String, preferredAccent: ClipSpeechAccent) -> String? {
        var bre: String? = nil
        var ame: String? = nil
        for m in DataDomainUtil.matches(bilingualSlashTokenRegex, in: raw) {
            guard let label = cap(m, 1, in: raw), let val = cap(m, 2, in: raw) else { continue }
            if label == "BrE" { bre = "/\(val)/" } else { ame = "/\(val)/" }
        }
        return formatBrEAmEPair(bre: bre, ame: ame, preferredAccent: preferredAccent)
    }

    // MARK: - Oxford English (NOAD / ODE) Parser

    private static func parseOxfordEnglish(raw: String, queriedTerm: String, preferredAccent: ClipSpeechAccent) -> LocalDictionaryEntry? {
        let line = collapseInlineSpaces(raw, collapseNewlines: true)
        guard !line.isEmpty else { return nil }
        let headerIPA = PhoneticFormatter.extractStandardIPA(
            fromDefinition: raw, queriedTerm: queriedTerm, preferredAccent: preferredAccent
        )
        let (headword, entryPron, mainStream) = splitOxfordHeader(from: line, fallbackIPA: headerIPA?.ipa)
        let (coreBody, tailSections) = splitOxfordMajorSections(from: mainStream)

        let promoted: (headword: String, pronunciation: String?, section: LocalDictionarySection)? =
            (queriedTerm.split(whereSeparator: \.isWhitespace).count >= 2 && headword.caseInsensitiveCompare(queriedTerm) != .orderedSame)
            ? tailSections.lazy.filter { $0.label == "PHRASAL VERBS" || $0.label == "PHRASES" }.compactMap { tail in
                extractOxfordPhraseSubentry(
                    from: tail.content, phrase: queriedTerm, baseHeadword: headword,
                    sectionLabel: tail.label == "PHRASAL VERBS" ? "PHRASAL VERB" : "PHRASE"
                )
            }.first : nil

        let sections: [LocalDictionarySection] = promoted.map { [$0.section] } ?? {
            var list = parseOxfordCoreSections(body: coreBody, entryPronunciation: entryPron)
            for tail in tailSections {
                let trimmed = trim(tail.content)
                guard !trimmed.isEmpty else { continue }
                let senses = (tail.label == "PHRASES" || tail.label == "PHRASAL VERBS")
                    ? splitOxfordSenses(from: trimmed) : [LocalDictionarySense(marker: nil, definition: trimmed)]
                if !senses.isEmpty { list.append(LocalDictionarySection(label: tail.label, senses: senses)) }
            }
            return list
        }()
        guard !sections.isEmpty else { return nil }
        return makeEntry(
            query: queriedTerm, headword: promoted?.headword ?? headword,
            pronunciation: promoted != nil ? promoted?.pronunciation : entryPron,
            format: "oxford_english", sections: sections, raw: raw
        )
    }

    private static func splitOxfordHeader(
        from text: String, fallbackIPA: String?
    ) -> (headword: String, pronunciation: String?, body: String) {
        let tokens = text.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = tokens.first else { return ("", fallbackIPA, text) }
        let hw = cleanHeadwordDisplay(String(first))
        var rest = tokens.count > 1 ? trim(text[first.endIndex...]) : ""
        if rest.first?.isNumber == true {
            let after = rest.drop(while: \.isNumber)
            if after.first == " " { rest = trim(String(after)) }
        }
        if let m = DataDomainUtil.firstMatch(oxfordGluedSyllablePOSRegex, in: rest),
           let fullR = Range(m.range, in: rest), let pos = cap(m, 2, in: rest)
        {
            let tail = trim(rest[fullR.upperBound...])
            rest = tail.isEmpty ? pos : "\(pos) \(tail)"
        } else if let m = DataDomainUtil.firstMatch(oxfordSyllabifiedTokenRegex, in: rest), let fullR = Range(m.range, in: rest),
                  let syl = cap(m, 1, in: rest), syl.replacingOccurrences(of: "·", with: "").caseInsensitiveCompare(hw) == .orderedSame
        {
            rest = trim(rest[fullR.upperBound...])
        }
        let pron = stripLeadingPipePronunciation(from: &rest, regex: pipePronunciationRegex, prefixLimit: 120) {
            PhoneticFormatter.normalizeOxfordPipePronunciation($0)
        }
        return (hw, pron ?? fallbackIPA, rest)
    }

    private static func splitOxfordMajorSections(
        from text: String
    ) -> (coreBody: String, labeledSections: [(label: String, content: String)]) {
        let markers: [(String?, Range<String.Index>)] = DataDomainUtil.matches(oxfordMajorSectionRegex, in: text).compactMap {
            guard let fullR = Range($0.range, in: text), let lbl = cap($0, 1, in: text) else { return nil }
            return (lbl, fullR)
        }
        guard !markers.isEmpty else { return (text, []) }
        let core = trim(text[..<markers[0].1.lowerBound])
        let labeled = sliceByMarkers(in: text, markers: markers, includePreamble: false).compactMap { m in m.label.map { ($0, m.content) } }
        return (core, labeled)
    }

    private static func parseOxfordCoreSections(body: String, entryPronunciation: String?) -> [LocalDictionarySection] {
        let t = trim(body)
        guard !t.isEmpty else { return [] }
        var offsets: [String.Index] = [t.startIndex]
        for m in DataDomainUtil.matches(oxfordPOSStartRegex, in: t) {
            guard let r = Range(m.range, in: t), r.lowerBound > t.startIndex else { continue }
            var p = r.lowerBound
            while p < t.endIndex && t[p].isWhitespace { p = t.index(after: p) }
            if let last = offsets.last, p > last { offsets.append(p) }
        }
        var sections: [LocalDictionarySection] = []
        for i in 0..<offsets.count {
            let slice = trim(t[offsets[i]..<(i + 1 < offsets.count ? offsets[i + 1] : t.endIndex)])
            if !slice.isEmpty,
               let sec = parseSingleOxfordSection(chunk: slice, entryPronunciation: entryPronunciation, isFirstSection: sections.isEmpty)
            { sections.append(sec) }
        }
        return sections
    }

    private static func parseSingleOxfordSection(
        chunk: String, entryPronunciation: String?, isFirstSection: Bool
    ) -> LocalDictionarySection? {
        var cursor = trim(chunk)
        guard !cursor.isEmpty else { return nil }
        var posLabel: String? = nil
        var grammarNotes: [String] = []
        var sectionPron: String? = nil
        if let m = DataDomainUtil.firstMatch(oxfordLeadingPOSRegex, in: cursor), let fullR = Range(m.range, in: cursor) {
            if let g1 = cap(m, 1, in: cursor) { grammarNotes.append("(\(g1))") }
            if let g2 = cap(m, 2, in: cursor) { posLabel = g2 }
            cursor = trim(cursor[fullR.upperBound...])
        }
        func recordPron(_ norm: String?) {
            if let norm, !(isFirstSection && norm == entryPronunciation) { sectionPron = norm }
        }
        for _ in 0..<3 {
            var consumed = false
            if let m = DataDomainUtil.firstMatch(oxfordGrammarNoteRegex, in: cursor), let r = Range(m.range, in: cursor) {
                let note = String(cursor[r]).trimmingCharacters(in: grammarTrimSet)
                if !note.isEmpty, note.hasPrefix("[") || note.contains("past") || note.contains("plural")
                    || note.contains("also ") || note.contains("|")
                {
                    grammarNotes.append(note)
                    cursor = trim(cursor[r.upperBound...])
                    consumed = true
                }
            }
            if let m = DataDomainUtil.firstMatch(oxfordRegisterPipeRegex, in: cursor), let fullR = Range(m.range, in: cursor),
               let reg = cap(m, 1, in: cursor), let pronRaw = cap(m, 2, in: cursor)
            {
                grammarNotes.append(reg)
                recordPron(PhoneticFormatter.normalizeOxfordPipePronunciation(pronRaw))
                cursor = trim(cursor[fullR.upperBound...])
                consumed = true
            } else if let norm = stripLeadingPipePronunciation(
                from: &cursor, regex: pipePronunciationRegex, prefixLimit: 120, format: PhoneticFormatter.normalizeOxfordPipePronunciation
            ) {
                recordPron(norm)
                consumed = true
            }
            if !consumed { break }
        }
        let senses = splitOxfordSenses(from: cursor)
        guard !senses.isEmpty else { return nil }
        return LocalDictionarySection(
            label: posLabel, pronunciation: sectionPron,
            grammarNote: grammarNotes.isEmpty ? nil : grammarNotes.joined(separator: " "), senses: senses
        )
    }

    private static func splitOxfordSenses(from text: String) -> [LocalDictionarySense] {
        let t = trim(text)
        guard !t.isEmpty else { return [] }
        var numbered: [(String?, Range<String.Index>)] = []
        var expected = 1
        for m in DataDomainUtil.matches(oxfordNumberedSenseRegex, in: t) {
            if let numStr = cap(m, 1, in: t), let val = Int(numStr), val == expected, let fullR = Range(m.range, in: t) {
                numbered.append((String(val), fullR))
                expected += 1
            }
        }
        var senses: [LocalDictionarySense] = []
        for block in sliceByMarkers(in: t, markers: numbered, includePreamble: true) {
            for (bIdx, part) in block.content.components(separatedBy: "•").enumerated() {
                let cleaned = trim(part)
                guard !cleaned.isEmpty else { continue }
                let (def, ex) = splitOxfordExamples(from: cleaned)
                if !def.isEmpty || !ex.isEmpty {
                    senses.append(LocalDictionarySense(marker: bIdx == 0 ? block.label : "•", definition: def, examples: ex))
                }
            }
        }
        return senses
    }

    private static func splitOxfordExamples(from text: String) -> (definition: String, examples: [String]) {
        guard let r = text.range(of: ": ") else { return (text, []) }
        let def = trim(text[..<r.lowerBound])
        let exPart = trim(text[r.upperBound...])
        guard def.count >= 8, !exPart.isEmpty else { return (text, []) }
        return (def, exPart.components(separatedBy: " | ").map(trim).filter { !$0.isEmpty })
    }

    private static func extractOxfordPhraseSubentry(
        from content: String, phrase: String, baseHeadword: String, sectionLabel: String
    ) -> (headword: String, pronunciation: String?, section: LocalDictionarySection)? {
        let cleanPhrase = trim(collapseInlineSpaces(phrase, collapseNewlines: false))
        guard !cleanPhrase.isEmpty else { return nil }
        let phraseRange: Range<String.Index>
        if DataDomainUtil.isPureASCII(cleanPhrase) {
            let needle = Array(cleanPhrase.utf8).map(DataDomainUtil.lowerASCII)
            var work = content
            let hit: (Int, Int)? = work.withUTF8 { buf in
                findFirstASCIIPhrase(
                    in: buf, needleLower: needle,
                    validBefore: { $1 == 0 || isASCIIPreBoundary($0[$1 - 1]) },
                    validAfter: { isWordBoundaryAt($0, index: $1) }
                )
            }
            guard let (s, e) = hit else { return nil }
            phraseRange = utf8Range(s, e, in: content)
        } else {
            let pat = #"(?:^|(?<=[\.\?!\)\s]))("# + NSRegularExpression.escapedPattern(for: cleanPhrase) + #")\b"#
            guard let rx = DataDomainUtil.regexCache.regex(pat, options: [.caseInsensitive]),
                  let m = DataDomainUtil.firstMatch(rx, in: content), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: content)
            else { return nil }
            phraseRange = r
        }

        let matchedPhrase = trim(content[phraseRange])
        var tail = trim(content[phraseRange.upperBound...])
        guard !tail.isEmpty else { return nil }
        let cleanBase = trim(baseHeadword)
        if !cleanBase.isEmpty && tail.utf8.contains(0x2E) {
            let nextPat = #"(?<=\.)\s+(?:[a-z][a-z'—\-]*\s+){0,3}"# + NSRegularExpression.escapedPattern(for: cleanBase)
                + #"[a-z]{0,3}(?:\s+[a-z][a-z'—\-]*){0,3}\s+(?:\||\(also|\(or|1\s)"#
            if let nextRx = DataDomainUtil.regexCache.regex(nextPat),
               let nm = DataDomainUtil.firstMatch(nextRx, in: tail), let nr = Range(nm.range, in: tail)
            {
                let prefixCand = trim(tail[..<nr.lowerBound])
                if prefixCand.count >= 12 { tail = prefixCand }
            }
        }
        let pron = stripLeadingPipePronunciation(from: &tail, regex: pipePronunciationRegex, prefixLimit: 120) {
            PhoneticFormatter.normalizeOxfordPipePronunciation($0)
        }
        let senses = splitOxfordSenses(from: tail)
        guard !senses.isEmpty else { return nil }
        return (matchedPhrase, pron, LocalDictionarySection(label: sectionLabel, senses: senses, isPromotedMatch: true))
    }

    // MARK: - Lossless Generic Fallback & Helpers

    private static func parseGenericFallback(raw: String, queriedTerm: String, preferredAccent: ClipSpeechAccent) -> LocalDictionaryEntry {
        let ipa = PhoneticFormatter.extractStandardIPA(fromDefinition: raw, queriedTerm: queriedTerm, preferredAccent: preferredAccent)
        let lines = DataDomainUtil.replaceMatches(multiNewlineRegex, in: raw, with: "\n\n")
            .components(separatedBy: "\n").map { trim(collapseInlineSpaces($0, collapseNewlines: false)) }.filter { !$0.isEmpty }
        let hw = !queriedTerm.isEmpty ? queriedTerm
            : (ipa?.headword.isEmpty == false ? (ipa?.headword ?? "") : String((lines.first ?? raw).prefix(48)))
        let senses = (lines.isEmpty ? [raw] : lines).map { LocalDictionarySense(marker: nil, definition: $0) }
        return makeEntry(query: queriedTerm, headword: hw, pronunciation: ipa?.ipa, format: "generic",
                         sections: [LocalDictionarySection(label: nil, senses: senses)], raw: raw)
    }

    private static func cleanHeadwordDisplay(_ raw: String) -> String { raw.trimmingCharacters(in: headwordTrimCharacters) }

    /// Zero-regex UTF-8 whitespace collapser (`[ \t\u00A0]+` or `[ \t\n\u00A0]+` -> `" "`), zero-allocation when clean.
    private static func collapseInlineSpaces(_ text: String, collapseNewlines: Bool) -> String {
        var work = text
        return work.withUTF8 { buf in
            let n = buf.count
            var prevSpace = false
            var needsWork = false
            var i = 0
            while i < n {
                let b = buf[i]
                if (b == 0x20 && prevSpace) || b == 0x09 || (collapseNewlines && b == 0x0A)
                    || (b == 0xC2 && i + 1 < n && buf[i + 1] == 0xA0)
                {
                    needsWork = true
                    break
                }
                prevSpace = (b == 0x20)
                i += 1
            }
            guard needsWork else { return text }
            var out: [UInt8] = []
            out.reserveCapacity(n)
            var inRun = false
            i = 0
            while i < n {
                let b = buf[i]
                let isNBSP = (b == 0xC2 && i + 1 < n && buf[i + 1] == 0xA0)
                if isNBSP || b == 0x20 || b == 0x09 || (collapseNewlines && b == 0x0A) {
                    if !inRun { out.append(0x20) }
                    inRun = true
                    i += isNBSP ? 2 : 1
                } else {
                    out.append(b)
                    inRun = false
                    i += 1
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
}
