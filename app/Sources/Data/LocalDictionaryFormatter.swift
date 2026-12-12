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

public enum LocalDictionaryFormatter {
    private static let outerTrimCharacters = CharacterSet(charactersIn: "\"'“”‘’()[]{}.,;:!?—–-·•")
    private static let headwordTrimCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•,;"))
    private static let headwordTokenTrimSet = CharacterSet(charactersIn: "1234567890·•,;")
    private static let slashPipeSpaceTrimSet = CharacterSet(charactersIn: " /|")
    private static let grammarTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))

    private static let corePOSAlt =
        #"adjective|adverb|noun|verb|preposition|conjunction|pronoun|determiner|exclamation|interjection|abbreviation"#
    private static let bilingualPOSAlt =
        #"intransitive verb|transitive verb|reflexive verb|linking verb|modal verb|auxiliary verb|phrasal verb|"#
        + corePOSAlt + #"|prefix|suffix|idiom|phrase"#
    private static let oxfordPOSAlt = corePOSAlt + #"|combining form|prefix|suffix"#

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
        #"^([A-Za-z][A-Za-z\-']*·[A-Za-z·\-']+?)("# + corePOSAlt + #")\b"#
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
    private static let bilingualVerbModifiersAll: [StaticString] = [
        "intransitive", "transitive", "reflexive", "linking", "modal", "auxiliary",
    ]

    @inline(__always) private static func cap(_ m: NSTextCheckingResult, _ g: Int, in t: String) -> String? {
        DataDomainUtil.capture(m, g, in: t, trimmed: true)
    }

    @inline(__always)
    private static func utf8Range(_ s: Int, _ e: Int, in text: String) -> Range<String.Index> {
        text.utf8.index(text.utf8.startIndex, offsetBy: s)..<text.utf8.index(text.utf8.startIndex, offsetBy: e)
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

    private static func regexMarkers(
        _ regex: NSRegularExpression?, in text: String, labelGroup: Int? = nil
    ) -> [(String?, Range<String.Index>)] {
        DataDomainUtil.matches(regex, in: text).compactMap { m in
            guard let fullR = Range(m.range, in: text) else { return nil }
            guard let g = labelGroup else { return (nil, fullR) }
            return cap(m, g, in: text).map { ($0, fullR) }
        }
    }

    private static func takePrefixGroup(_ regex: NSRegularExpression?, _ group: Int = 1, from cursor: inout String) -> String? {
        guard let m = DataDomainUtil.firstMatch(regex, in: cursor), let fullR = Range(m.range, in: cursor),
              let val = cap(m, group, in: cursor), !val.isEmpty
        else { return nil }
        cursor = cursor[fullR.upperBound...].trimmed
        return val
    }

    private static func sliceByMarkers(
        in text: String, markers: [(label: String?, range: Range<String.Index>)], includePreamble: Bool
    ) -> [(label: String?, content: String)] {
        guard !markers.isEmpty else { return [(nil, text)] }
        var out: [(String?, String)] = []
        out.reserveCapacity(markers.count + 1)
        if includePreamble && markers[0].range.lowerBound > text.startIndex {
            let lead = text[..<markers[0].range.lowerBound].trimmed
            if !lead.isEmpty { out.append((nil, lead)) }
        }
        for i in 0..<markers.count {
            let end = (i + 1 < markers.count) ? markers[i + 1].range.lowerBound : text.endIndex
            let slice = text[markers[i].range.upperBound..<end].trimmed
            if !slice.isEmpty { out.append((markers[i].label, slice)) }
        }
        return out
    }

    public static func normalizeQuery(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let s = DataDomainUtil.normalizeLineEndings(
            DataDomainUtil.normalizeSmartQuotes(raw, includeDouble: false), replacement: " "
        )
        return collapseInlineSpaces(s, collapseNewlines: false).trimmed.trimmingCharacters(in: outerTrimCharacters).trimmed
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
        return cleaned.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { $0.isEmpty ? nil : URL(string: "dict://\($0)") }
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

    private struct ParseCacheKey: Hashable {
        let definition: String
        let queriedTerm: String
        let preferredAccent: ClipSpeechAccent

        func hash(into hasher: inout Hasher) {
            DataDomainUtil.fastHashASCII(definition, into: &hasher)
            DataDomainUtil.fastHashASCII(queriedTerm, into: &hasher)
            hasher.combine(preferredAccent)
        }
    }
    private static let parseCache = DataDomainUtil.BoundedCache<ParseCacheKey, LocalDictionaryEntry?>(capacity: 128)

    public static func purgeMemoryCaches() {
        parseCache.removeAll(keepingCapacity: false)
    }

    public static func parse(
        definition: String, queriedTerm: String, preferredAccent: ClipSpeechAccent = .british
    ) -> LocalDictionaryEntry? {
        let key = ParseCacheKey(definition: definition, queriedTerm: queriedTerm, preferredAccent: preferredAccent)
        return parseCache.getOrInsert(key) {
            let norm = DataDomainUtil.normalizeLineEndings(definition)
            let raw = (isGuaranteedAlreadyNFC(norm) ? norm : norm.precomposedStringWithCanonicalMapping).trimmed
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
    }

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
        if sample.utf8.contains(0x7C), DataDomainUtil.firstMatch(bilingualPipePronRegex, in: sample) != nil { return true }
        if sample.utf8.contains(0x2F), DataDomainUtil.firstMatch(bilingualSlashPronRegex, in: sample) != nil { return true }
        if sample.utf8.contains(0x2E), DataDomainUtil.firstMatch(bilingualLetterSectionRegex, in: sample) != nil { return true }
        return false
    }

    private static func isOxfordEnglishFormat(_ text: String) -> Bool {
        let sample = String(text.prefix(1600))
        if sample.utf8.contains(0xC2) {
            let afterFirst = sample.firstIndex(where: \.isWhitespace).map { sample[$0...].trimmed } ?? ""
            if DataDomainUtil.firstMatch(oxfordGluedSyllablePOSRegex, in: afterFirst) != nil { return true }
        }
        if text.utf8.contains(where: { $0 == 0x50 || $0 == 0x44 || $0 == 0x4F || $0 == 0x55 || $0 == 0x54 }),
           DataDomainUtil.firstMatch(oxfordMajorSectionRegex, in: text) != nil { return true }
        if sample.utf8.contains(0x7C) {
            if sample.contains("•") || DataDomainUtil.firstMatch(oxfordPOSStartRegex, in: sample) != nil { return true }
            if DataDomainUtil.firstMatch(pipePronunciationRegex, in: String(sample.prefix(160))) != nil { return true }
        }
        return false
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
        let t = cut.trimmed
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
        let posCount = includePipeAndExtraPOS ? bilingualSinglePOSAll.count : 4
        for idx in 0..<posCount {
            let kw = bilingualSinglePOSAll[idx]
            if DataDomainUtil.matchASCIIWord(buf, at: p, lower: kw), isWordBoundaryAt(buf, index: p + kw.utf8CodeUnitCount) { return true }
        }
        let modCount = includePipeAndExtraPOS ? bilingualVerbModifiersAll.count : 3
        for idx in 0..<modCount {
            let mod = bilingualVerbModifiersAll[idx]
            if DataDomainUtil.matchASCIIWord(buf, at: p, lower: mod) {
                var q = p + mod.utf8CodeUnitCount
                let afterMod = q
                while q < n && (buf[q] == 0x20 || buf[q] == 0x09) { q += 1 }
                if q > afterMod, DataDomainUtil.matchASCIIWord(buf, at: q, lower: "verb"), isWordBoundaryAt(buf, index: q + 4) {
                    return true
                }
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
        text = text[fullR.upperBound...].trimmed
        return format(inner)
    }

    private static func extractBilingualPhrasalSlice(
        from text: String, phrase: String, baseHeadword: String, preferredAccent: ClipSpeechAccent
    ) -> (headword: String, pronunciation: String?, body: String)? {
        let cleanPhrase = collapseInlineSpaces(phrase, collapseNewlines: false).trimmed
        guard !cleanPhrase.isEmpty else { return nil }
        let cleanBase = baseHeadword.trimmed
        let matchedHeadword: String
        var body: String

        if DataDomainUtil.isPureASCII(cleanPhrase) && (cleanBase.isEmpty || DataDomainUtil.isPureASCII(cleanBase)) {
            let phraseLower = Array(cleanPhrase.utf8).map(DataDomainUtil.lowerASCII)
            let baseLower = Array(cleanBase.utf8).map(DataDomainUtil.lowerASCII)
            let (pLen, bLen) = (phraseLower.count, baseLower.count)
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
            matchedHeadword = text[utf8Range(ps, pe, in: text)].trimmed
            body = text[utf8Range(pe, se, in: text)].trimmed
        } else {
            let pat = #"(?:^|(?<=[\s\u4E00-\u9FFF。！？；\.\?\!›»\)]))("# + NSRegularExpression.escapedPattern(for: cleanPhrase)
                + #")(?=\s+(?:A\.|\[|①|\|\s*(?:BrE|AmE|NAmE)"#
                + #"|(?:intransitive|transitive|reflexive|linking|modal|auxiliary)\s+verb\b"#
                + #"|verb\b|noun\b|adjective\b|adverb\b|preposition\b|exclamation\b))"#
            guard let rx = DataDomainUtil.cachedRegex(pat, options: [.caseInsensitive]),
                  let m = DataDomainUtil.firstMatch(rx, in: text), m.numberOfRanges > 1, let pr = Range(m.range(at: 1), in: text)
            else { return nil }
            matchedHeadword = text[pr].trimmed
            var sliceEnd = text.endIndex
            if !cleanBase.isEmpty {
                let nextPat = #"(?<=[\s\u4E00-\u9FFF。！？；\.\?\!›»\)])"# + NSRegularExpression.escapedPattern(for: cleanBase)
                    + #"\s+[a-z]{2,14}(?:\s+[a-z]{2,14})?"#
                    + #"(?=\s+(?:A\.|\[|①|(?:intransitive|transitive|reflexive)\s+verb\b|verb\b|noun\b|adjective\b|adverb\b))"#
                for tm in DataDomainUtil.cachedRegex(nextPat, options: [.caseInsensitive])?
                    .matches(in: text, range: NSRange(pr.upperBound..<text.endIndex, in: text)) ?? []
                {
                    guard let r = Range(tm.range, in: text) else { continue }
                    let lb = text.index(r.lowerBound, offsetBy: -16, limitedBy: pr.upperBound) ?? pr.upperBound
                    let before = text[lb..<r.lowerBound].lowercased()
                    if !before.contains("to ") && !before.contains("[") && !before.contains("▸")
                        && text[r].trimmed.caseInsensitiveCompare(cleanPhrase) != .orderedSame
                    {
                        sliceEnd = r.lowerBound
                        break
                    }
                }
            }
            body = text[pr.upperBound..<sliceEnd].trimmed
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
            (cleanHeadwordDisplay(text[..<r.lowerBound].trimmed), pron, text[(keepMatch ? r.lowerBound : r.upperBound)...].trimmed)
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
            let rest = text.dropFirst(hw.count).trimmed
            return (cleanHeadwordDisplay(hw), nil, rest.isEmpty ? text : rest)
        }
        return (hw, nil, text)
    }

    private static func parseBilingualSections(
        body: String, preferredAccent: ClipSpeechAccent, isPromotedMatch: Bool
    ) -> [LocalDictionarySection] {
        guard let t = DataDomainUtil.nonEmpty(body) else { return [] }
        return sliceByMarkers(in: t, markers: regexMarkers(bilingualLetterSectionRegex, in: t), includePreamble: true).compactMap {
            parseSingleBilingualSection(content: $0.content, preferredAccent: preferredAccent, isPromotedMatch: isPromotedMatch)
        }
    }

    private static func parseSingleBilingualSection(
        content: String, preferredAccent: ClipSpeechAccent, isPromotedMatch: Bool
    ) -> LocalDictionarySection? {
        guard var cursor = DataDomainUtil.nonEmpty(content) else { return nil }
        var posLabel: String?
        var grammarNotes: [String] = []
        if let m = DataDomainUtil.firstMatch(bilingualLeadingPOSRegex, in: cursor), let fullR = Range(m.range, in: cursor) {
            if let g1 = cap(m, 1, in: cursor) { grammarNotes.append("[\(g1)]") }
            if let g2 = cap(m, 2, in: cursor) { grammarNotes.append(g2) }
            if let g3 = cap(m, 3, in: cursor) { posLabel = g3 }
            cursor = cursor[fullR.upperBound...].trimmed
        }
        let sectionPron = stripLeadingPipePronunciation(from: &cursor, regex: bilingualPipePronRegex, prefixLimit: 140) {
            formatBilingualPronunciation($0, preferredAccent: preferredAccent)
        }
        if cursor.utf8.first == 0x5B, let g1 = takePrefixGroup(bilingualBracketAfterPOSRegex, from: &cursor) {
            grammarNotes.append("[\(g1)]")
        }
        if let b0 = cursor.utf8.first, b0 == 0x70 || b0 == 0x63 || b0 == 0x73 || b0 == 0x74 || b0 == 0x61,
           let inf = takePrefixGroup(bilingualInflectionPrefixRegex, from: &cursor) { grammarNotes.append(inf) }
        let senses = splitBilingualSenses(from: cursor)
        guard !senses.isEmpty else { return nil }
        return LocalDictionarySection(
            label: posLabel, pronunciation: sectionPron,
            grammarNote: grammarNotes.isEmpty ? nil : grammarNotes.joined(separator: " · "),
            senses: senses, isPromotedMatch: isPromotedMatch
        )
    }

    private static func splitBilingualSenses(from text: String) -> [LocalDictionarySense] {
        guard let t = DataDomainUtil.nonEmpty(text) else { return [] }
        var markers: [(String?, Range<String.Index>)] = []
        forEachE2Marker(in: t, match: { $0 == 0x91 && (0xA0...0xB3).contains($1) }) { s, e in
            markers.append((String(t[s..<e]), s..<e))
            return true
        }
        return sliceByMarkers(in: t, markers: markers, includePreamble: true).compactMap { block in
            let (def, examples) = splitBilingualExamples(from: block.content)
            return (!def.isEmpty || !examples.isEmpty)
                ? LocalDictionarySense(marker: block.label, definition: def, examples: examples) : nil
        }
    }

    private static func splitBilingualExamples(from chunk: String) -> (definition: String, examples: [String]) {
        guard chunk.utf8.contains(0xE2) else { return (formatBilingualSpacing(chunk), []) }
        var segStart = chunk.startIndex
        var firstSeg: String?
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
        let text = collapseInlineSpaces(raw, collapseNewlines: false).trimmed
        return text.utf8.contains(0xE2)
            ? text.replacingOccurrences(of: "›(", with: "› (").replacingOccurrences(of: ")‹", with: ") ‹") : text
    }

    private static func formatBrEAmEPair(bre: String?, ame: String?, preferredAccent: ClipSpeechAccent) -> String? {
        if let bre, let ame {
            return bre == ame ? bre : (preferredAccent == .american ? "AmE \(ame) · BrE \(bre)" : "BrE \(bre) · AmE \(ame)")
        }
        return bre.map { "BrE \($0)" } ?? ame.map { "AmE \($0)" }
    }

    private static func formatBilingualPronunciation(_ inner: String, preferredAccent: ClipSpeechAccent) -> String? {
        guard let t = DataDomainUtil.nonEmpty(collapseInlineSpaces(inner, collapseNewlines: false)) else { return nil }
        var (bre, ame): (String?, String?) = (nil, nil)
        for part in t.split(separator: ",", omittingEmptySubsequences: true) {
            let p = part.trimmed
            for (pfx, isBrE) in [("BrE ", true), ("AmE ", false), ("NAmE ", false)] where p.hasPrefix(pfx) {
                let v = String(p.dropFirst(pfx.count)).trimmingCharacters(in: slashPipeSpaceTrimSet)
                if !v.isEmpty { if isBrE { bre = "/\(v)/" } else { ame = "/\(v)/" } }
            }
        }
        return formatBrEAmEPair(bre: bre, ame: ame, preferredAccent: preferredAccent)
            ?? "/\(t.trimmingCharacters(in: slashPipeSpaceTrimSet))/"
    }

    private static func formatBilingualSlashPronunciation(_ raw: String, preferredAccent: ClipSpeechAccent) -> String? {
        var (bre, ame): (String?, String?) = (nil, nil)
        for m in DataDomainUtil.matches(bilingualSlashTokenRegex, in: raw) {
            guard let label = cap(m, 1, in: raw), let val = cap(m, 2, in: raw) else { continue }
            if label == "BrE" { bre = "/\(val)/" } else { ame = "/\(val)/" }
        }
        return formatBrEAmEPair(bre: bre, ame: ame, preferredAccent: preferredAccent)
    }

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
                guard let trimmed = DataDomainUtil.nonEmpty(tail.content) else { continue }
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
        var rest = tokens.count > 1 ? text[first.endIndex...].trimmed : ""
        if rest.first?.isNumber == true {
            let after = rest.drop(while: \.isNumber)
            if after.first == " " { rest = after.trimmed }
        }
        if let pos = takePrefixGroup(oxfordGluedSyllablePOSRegex, 2, from: &rest) {
            rest = rest.isEmpty ? pos : "\(pos) \(rest)"
        } else if let m = DataDomainUtil.firstMatch(oxfordSyllabifiedTokenRegex, in: rest), let fullR = Range(m.range, in: rest),
                  cap(m, 1, in: rest)?.replacingOccurrences(of: "·", with: "").caseInsensitiveCompare(hw) == .orderedSame
        {
            rest = rest[fullR.upperBound...].trimmed
        }
        let pron = stripLeadingPipePronunciation(from: &rest, regex: pipePronunciationRegex, prefixLimit: 120) {
            PhoneticFormatter.normalizeOxfordPipePronunciation($0)
        }
        return (hw, pron ?? fallbackIPA, rest)
    }

    private static func splitOxfordMajorSections(
        from text: String
    ) -> (coreBody: String, labeledSections: [(label: String, content: String)]) {
        let markers = regexMarkers(oxfordMajorSectionRegex, in: text, labelGroup: 1)
        guard !markers.isEmpty else { return (text, []) }
        let labeled = sliceByMarkers(in: text, markers: markers, includePreamble: false).compactMap { m in m.label.map { ($0, m.content) } }
        return (text[..<markers[0].1.lowerBound].trimmed, labeled)
    }

    private static func parseOxfordCoreSections(body: String, entryPronunciation: String?) -> [LocalDictionarySection] {
        guard let t = DataDomainUtil.nonEmpty(body) else { return [] }
        var offsets: [String.Index] = [t.startIndex]
        for m in DataDomainUtil.matches(oxfordPOSStartRegex, in: t) {
            guard let r = Range(m.range, in: t), r.lowerBound > t.startIndex else { continue }
            var p = r.lowerBound
            while p < t.endIndex && t[p].isWhitespace { p = t.index(after: p) }
            if let last = offsets.last, p > last { offsets.append(p) }
        }
        var sections: [LocalDictionarySection] = []
        for i in offsets.indices {
            let slice = t[offsets[i]..<(i + 1 < offsets.count ? offsets[i + 1] : t.endIndex)].trimmed
            if !slice.isEmpty,
               let sec = parseSingleOxfordSection(chunk: slice, entryPronunciation: entryPronunciation, isFirstSection: sections.isEmpty)
            { sections.append(sec) }
        }
        return sections
    }

    private static func parseSingleOxfordSection(
        chunk: String, entryPronunciation: String?, isFirstSection: Bool
    ) -> LocalDictionarySection? {
        guard var cursor = DataDomainUtil.nonEmpty(chunk) else { return nil }
        var posLabel: String?
        var grammarNotes: [String] = []
        var sectionPron: String?
        if let m = DataDomainUtil.firstMatch(oxfordLeadingPOSRegex, in: cursor), let fullR = Range(m.range, in: cursor) {
            if let g1 = cap(m, 1, in: cursor) { grammarNotes.append("(\(g1))") }
            if let g2 = cap(m, 2, in: cursor) { posLabel = g2 }
            cursor = cursor[fullR.upperBound...].trimmed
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
                    cursor = cursor[r.upperBound...].trimmed
                    consumed = true
                }
            }
            if let m = DataDomainUtil.firstMatch(oxfordRegisterPipeRegex, in: cursor), let fullR = Range(m.range, in: cursor),
               let reg = cap(m, 1, in: cursor), let pronRaw = cap(m, 2, in: cursor)
            {
                grammarNotes.append(reg)
                recordPron(PhoneticFormatter.normalizeOxfordPipePronunciation(pronRaw))
                cursor = cursor[fullR.upperBound...].trimmed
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
        guard let t = DataDomainUtil.nonEmpty(text) else { return [] }
        var numbered: [(String?, Range<String.Index>)] = []
        var expected = 1
        for m in DataDomainUtil.matches(oxfordNumberedSenseRegex, in: t) {
            if let numStr = cap(m, 1, in: t), Int(numStr) == expected, let fullR = Range(m.range, in: t) {
                numbered.append((String(expected), fullR))
                expected += 1
            }
        }
        return sliceByMarkers(in: t, markers: numbered, includePreamble: true).flatMap { block in
            let parts = block.content.split(separator: "•", omittingEmptySubsequences: false)
            return parts.enumerated().compactMap { bIdx, part -> LocalDictionarySense? in
                let cleaned = part.trimmed
                guard !cleaned.isEmpty else { return nil }
                let (def, ex) = splitOxfordExamples(from: cleaned)
                let marker = bIdx == 0 ? block.label : "•"
                return (!def.isEmpty || !ex.isEmpty) ? LocalDictionarySense(marker: marker, definition: def, examples: ex) : nil
            }
        }
    }

    private static func splitOxfordExamples(from text: String) -> (definition: String, examples: [String]) {
        guard let r = text.range(of: ": ") else { return (text, []) }
        let (def, exPart) = (text[..<r.lowerBound].trimmed, text[r.upperBound...].trimmed)
        guard def.count >= 8, !exPart.isEmpty else { return (text, []) }
        return (def, exPart.components(separatedBy: " | ").compactMap(DataDomainUtil.nonEmpty))
    }

    private static func extractOxfordPhraseSubentry(
        from content: String, phrase: String, baseHeadword: String, sectionLabel: String
    ) -> (headword: String, pronunciation: String?, section: LocalDictionarySection)? {
        guard let cleanPhrase = DataDomainUtil.nonEmpty(collapseInlineSpaces(phrase, collapseNewlines: false)) else { return nil }
        let phraseRange: Range<String.Index>
        if DataDomainUtil.isPureASCII(cleanPhrase) {
            let needle = Array(cleanPhrase.utf8).map(DataDomainUtil.lowerASCII)
            var work = content
            guard let (s, e) = work.withUTF8({ buf in
                findFirstASCIIPhrase(
                    in: buf, needleLower: needle,
                    validBefore: { $1 == 0 || isASCIIPreBoundary($0[$1 - 1]) },
                    validAfter: { isWordBoundaryAt($0, index: $1) }
                )
            }) else { return nil }
            phraseRange = utf8Range(s, e, in: content)
        } else {
            let pat = #"(?:^|(?<=[\.\?!\)\s]))("# + NSRegularExpression.escapedPattern(for: cleanPhrase) + #")\b"#
            guard let rx = DataDomainUtil.cachedRegex(pat, options: [.caseInsensitive]),
                  let m = DataDomainUtil.firstMatch(rx, in: content), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: content)
            else { return nil }
            phraseRange = r
        }

        let matchedPhrase = content[phraseRange].trimmed
        guard var tail = DataDomainUtil.nonEmpty(String(content[phraseRange.upperBound...])) else { return nil }
        let cleanBase = baseHeadword.trimmed
        if !cleanBase.isEmpty && tail.utf8.contains(0x2E) {
            let nextPat = #"(?<=\.)\s+(?:[a-z][a-z'—\-]*\s+){0,3}"# + NSRegularExpression.escapedPattern(for: cleanBase)
                + #"[a-z]{0,3}(?:\s+[a-z][a-z'—\-]*){0,3}\s+(?:\||\(also|\(or|1\s)"#
            if let nextRx = DataDomainUtil.cachedRegex(nextPat),
               let nm = DataDomainUtil.firstMatch(nextRx, in: tail), let nr = Range(nm.range, in: tail)
            {
                let prefixCand = tail[..<nr.lowerBound].trimmed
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

    private static func parseGenericFallback(raw: String, queriedTerm: String, preferredAccent: ClipSpeechAccent) -> LocalDictionaryEntry {
        let ipa = PhoneticFormatter.extractStandardIPA(fromDefinition: raw, queriedTerm: queriedTerm, preferredAccent: preferredAccent)
        let lines = raw.split(separator: "\n").compactMap {
            DataDomainUtil.nonEmpty(collapseInlineSpaces(String($0), collapseNewlines: false))
        }
        let hw = !queriedTerm.isEmpty ? queriedTerm
            : (ipa?.headword.isEmpty == false ? (ipa?.headword ?? "") : String((lines.first ?? raw).prefix(48)))
        let senses = (lines.isEmpty ? [raw] : lines).map { LocalDictionarySense(marker: nil, definition: $0) }
        return makeEntry(query: queriedTerm, headword: hw, pronunciation: ipa?.ipa, format: "generic",
                         sections: [LocalDictionarySection(label: nil, senses: senses)], raw: raw)
    }

    private static func cleanHeadwordDisplay(_ raw: String) -> String { raw.trimmingCharacters(in: headwordTrimCharacters) }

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
