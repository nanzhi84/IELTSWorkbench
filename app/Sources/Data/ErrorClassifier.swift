import Foundation

public struct ListeningClassificationInput: Codable, Hashable, Sendable {
    public let qNum: Int
    public let part: Int
    public let userAnswer: String
    public let correctAnswer: String
    public let isCorrect: Bool
    public let isGuessed: Bool
    public let transcriptExcerpt: String

    public init(
        qNum: Int, part: Int = 1, userAnswer: String, correctAnswer: String,
        isCorrect: Bool, isGuessed: Bool = false, transcriptExcerpt: String = ""
    ) {
        self.qNum = qNum
        self.part = part
        self.userAnswer = userAnswer
        self.correctAnswer = correctAnswer
        self.isCorrect = isCorrect
        self.isGuessed = isGuessed
        self.transcriptExcerpt = transcriptExcerpt
    }

    private enum CodingKeys: String, CodingKey {
        case part
        case qNum = "q_num"
        case userAnswer = "user_answer"
        case correctAnswer = "correct_answer"
        case isCorrect = "is_correct"
        case isGuessed = "is_guessed"
        case transcriptExcerpt = "transcript_excerpt"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qNum = try c.decode(Int.self, forKey: .qNum)
        part = try c.decodeIfPresent(Int.self, forKey: .part) ?? 1
        userAnswer = try c.decodeIfPresent(String.self, forKey: .userAnswer) ?? ""
        correctAnswer = try c.decodeIfPresent(String.self, forKey: .correctAnswer) ?? ""
        isCorrect = try c.decode(Bool.self, forKey: .isCorrect)
        isGuessed = try c.decodeIfPresent(Bool.self, forKey: .isGuessed) ?? false
        transcriptExcerpt = try c.decodeIfPresent(String.self, forKey: .transcriptExcerpt) ?? ""
    }
}

public struct ListeningClassificationOutput: Codable, Hashable, Sendable {
    public let qNum: Int
    public let autoErrorType: String

    private enum CodingKeys: String, CodingKey {
        case qNum = "q_num"
        case autoErrorType = "auto_error_type"
    }
}

public enum ErrorClassifier {
    private static let teenTyMap: [String: String] = {
        let pairs = [
            ("13", "30"), ("14", "40"), ("15", "50"), ("16", "60"), ("17", "70"), ("18", "80"), ("19", "90"),
            ("thirteen", "thirty"), ("fourteen", "forty"), ("fifteen", "fifty"), ("sixteen", "sixty"),
            ("seventeen", "seventy"), ("eighteen", "eighty"), ("nineteen", "ninety"),
        ]
        var map: [String: String] = [:]
        map.reserveCapacity(pairs.count * 2)
        for (a, b) in pairs {
            map[a] = b
            map[b] = a
        }
        return map
    }()

    private static let answerTrimSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
    private static let inflectionSuffixes = ["s", "es", "ed", "ing"]
    private static let variantSplitRegex = DataDomainUtil.rx(#"[;；|]|(?<!\d)/(?!\d)"#)
    private static let optionalParentheticalRegex = DataDomainUtil.rx(#"\(([^()]{1,24})\)"#)
    private static let maxEditDistanceLength = 256

    // Exact bitmasks for ASCII bytes (< 128) in `CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)`.
    private static let asciiTrimLowMask: UInt64 =
        (1 << 9) | (1 << 10) | (1 << 11) | (1 << 12) | (1 << 13)
        | (1 << 32) | (1 << 33) | (1 << 34) | (1 << 35) | (1 << 37) | (1 << 38) | (1 << 39)
        | (1 << 40) | (1 << 41) | (1 << 42) | (1 << 44) | (1 << 45) | (1 << 46) | (1 << 47)
        | (1 << 58) | (1 << 59) | (1 << 63)
    private static let asciiTrimHighMask: UInt64 =
        (1 << 0) | (1 << (91 - 64)) | (1 << (92 - 64)) | (1 << (93 - 64))
        | (1 << (95 - 64)) | (1 << (123 - 64)) | (1 << (125 - 64))

    @inline(__always)
    private static func isASCIITrimByte(_ b: UInt8) -> Bool {
        b < 64 ? ((asciiTrimLowMask & (UInt64(1) << b)) != 0) : ((asciiTrimHighMask & (UInt64(1) << (b - 64))) != 0)
    }

    @inline(__always)
    private static func isBlankString(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        for b in text.utf8 {
            if b >= 128 { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !DataDomainUtil.isASCIIWhitespace(b) { return false }
        }
        return true
    }

    @inline(__always)
    private static func isSimpleSingleVariantASCII(_ raw: String) -> Bool {
        for b in raw.utf8 where b == 59 || b == 124 || b == 47 || b == 40 || b >= 128 { return false }
        return true
    }

    /// Classifies listening question items according to SPEC Section 5.2 local auto-screening rules.
    public static func classifyListening(_ items: [ListeningClassificationInput]) -> [ListeningClassificationOutput] {
        let count = items.count
        guard count > 0 else { return [] }
        let order: [Int]? = (1..<count).contains { items[$0].qNum < items[$0 - 1].qNum }
            ? items.indices.sorted { items[$0].qNum < items[$1].qNum } : nil

        var outputs = [ListeningClassificationOutput](repeating: .init(qNum: 0, autoErrorType: ""), count: count)
        var prevBlankIdx = -1
        var prevBlankQNum = Int.min
        var runLen = 0
        for step in 0..<count {
            let idx = order?[step] ?? step
            let item = items[idx]
            let err: String
            if item.isCorrect {
                runLen = 0
                err = item.isGuessed ? ListeningErrorType.guessedLucky.rawValue : ""
            } else if isBlankString(item.userAnswer) {
                if runLen > 0 && item.qNum == prevBlankQNum + 1 {
                    runLen += 1
                    if runLen == 2 {
                        outputs[prevBlankIdx] = .init(qNum: items[prevBlankIdx].qNum, autoErrorType: ListeningErrorType.lostTrack.rawValue)
                    }
                    err = ListeningErrorType.lostTrack.rawValue
                } else {
                    runLen = 1
                    err = ListeningErrorType.missedBlank.rawValue
                }
                prevBlankIdx = idx
                prevBlankQNum = item.qNum
            } else {
                runLen = 0
                err = classifyNonBlankWrongItem(item)
            }
            outputs[idx] = .init(qNum: item.qNum, autoErrorType: err)
        }
        return outputs
    }

    public static func classifyDrafts(_ drafts: [CapturedQuestionDraft]) -> [CapturedQuestionDraft] {
        let inputs = drafts.map {
            ListeningClassificationInput(
                qNum: $0.qNum, part: $0.part, userAnswer: $0.userAnswer, correctAnswer: $0.correctAnswer,
                isCorrect: $0.isCorrect, isGuessed: $0.isGuessed, transcriptExcerpt: $0.transcriptExcerpt
            )
        }
        return zip(drafts, classifyListening(inputs)).map { draft, result in
            var copy = draft
            copy.autoErrorType = result.autoErrorType
            return copy
        }
    }

    private static func classifyNonBlankWrongItem(_ item: ListeningClassificationInput) -> String {
        let normalizedUser = normalizeAnswer(item.userAnswer)
        if isSimpleSingleVariantASCII(item.correctAnswer) {
            if isSpellingOrFormError(user: normalizedUser, correct: normalizeAnswer(item.correctAnswer)) {
                return ListeningErrorType.spellingForm.rawValue
            }
        } else {
            let variants = normalizedAnswerVariants(from: item.correctAnswer)
            let candidates = variants.isEmpty ? [normalizeAnswer(item.correctAnswer)] : variants
            if candidates.contains(where: { isSpellingOrFormError(user: normalizedUser, correct: $0) }) {
                return ListeningErrorType.spellingForm.rawValue
            }
        }
        return isDistractorTrap(normalizedUser: normalizedUser, transcriptExcerpt: item.transcriptExcerpt)
            ? ListeningErrorType.distractorTrap.rawValue
            : ListeningErrorType.needsReview.rawValue
    }

    private static func normalizeAnswer(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var copy = raw
        if let fast: String = copy.withUTF8({ buf in
            let count = buf.count
            for i in 0..<count where buf[i] >= 128 { return nil }
            var start = 0
            var end = count
            while start < end && isASCIITrimByte(buf[start]) { start += 1 }
            while end > start && isASCIITrimByte(buf[end - 1]) { end -= 1 }
            guard start < end else { return "" }

            var alreadyNorm = (start == 0 && end == count)
            if alreadyNorm {
                var prevSpace = false
                for i in start..<end {
                    let b = buf[i]
                    if (b >= 65 && b <= 90) || (b == 32 && prevSpace) || (b != 32 && DataDomainUtil.isASCIIWhitespace(b)) {
                        alreadyNorm = false
                        break
                    }
                    prevSpace = (b == 32)
                }
            }
            if alreadyNorm { return raw }

            var out: [UInt8] = []
            out.reserveCapacity(end - start)
            var inWS = false
            for i in start..<end {
                let b = buf[i]
                if DataDomainUtil.isASCIIWhitespace(b) {
                    if !inWS { out.append(32) }
                    inWS = true
                } else {
                    inWS = false
                    out.append(DataDomainUtil.lowerASCII(b))
                }
            }
            return String(decoding: out, as: UTF8.self)
        }) { return fast }
        return raw.trimmingCharacters(in: answerTrimSet).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func normalizedAnswerVariants(from raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        if isSimpleSingleVariantASCII(raw) {
            let norm = normalizeAnswer(raw)
            return norm.isEmpty ? [] : [norm]
        }
        let trimmed = DataDomainUtil.trimWS(raw)
        guard !trimmed.isEmpty else { return [] }
        let parts: [String] = splitVariantsFastASCII(trimmed) ?? {
            let ms = DataDomainUtil.matches(variantSplitRegex, in: trimmed)
            guard !ms.isEmpty else { return [trimmed] }
            var segs: [String] = []
            segs.reserveCapacity(ms.count + 1)
            var cursor = trimmed.startIndex
            for m in ms {
                if let r = Range(m.range, in: trimmed) {
                    segs.append(String(trimmed[cursor..<r.lowerBound]))
                    cursor = r.upperBound
                }
            }
            segs.append(String(trimmed[cursor...]))
            return segs
        }()
        if parts.count == 1 && !parts[0].contains("(") {
            let norm = normalizeAnswer(parts[0])
            return norm.isEmpty ? [] : [norm]
        }
        var seen = Set<String>()
        return parts.flatMap(expandOptionalParentheticals).map(normalizeAnswer).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func splitVariantsFastASCII(_ trimmed: String) -> [String]? {
        var copy = trimmed
        return copy.withUTF8 { buf in
            let count = buf.count
            for i in 0..<count where buf[i] >= 128 { return nil }
            var segs: [String] = []
            var segStart = 0
            for i in 0..<count {
                let b = buf[i]
                let isSep = (b == 59 || b == 124) || (b == 47
                    && !(i > 0 && buf[i - 1] >= 48 && buf[i - 1] <= 57)
                    && !(i + 1 < count && buf[i + 1] >= 48 && buf[i + 1] <= 57))
                if isSep {
                    segs.append(String(decoding: UnsafeBufferPointer(rebasing: buf[segStart..<i]), as: UTF8.self))
                    segStart = i + 1
                }
            }
            if segs.isEmpty { return [trimmed] }
            segs.append(String(decoding: UnsafeBufferPointer(rebasing: buf[segStart..<count]), as: UTF8.self))
            return segs
        }
    }

    public static func answersMatch(userAnswer: String, correctAnswer: String) -> Bool {
        let normUser = normalizeAnswer(userAnswer)
        guard !normUser.isEmpty else { return false }
        return normalizedAnswerVariants(from: correctAnswer).contains(normUser)
    }

    private static func expandOptionalParentheticals(_ raw: String) -> [String] {
        let trimmed = DataDomainUtil.trimWS(raw)
        guard !trimmed.isEmpty, trimmed.contains("(") else { return [trimmed] }
        let ms = DataDomainUtil.matches(optionalParentheticalRegex, in: trimmed)
        guard !ms.isEmpty, ms.count <= 3 else { return [trimmed] }

        var variants = [""]
        var cursor = trimmed.startIndex
        for m in ms {
            guard m.numberOfRanges >= 2, let fullR = Range(m.range, in: trimmed),
                  let innerR = Range(m.range(at: 1), in: trimmed)
            else { return [trimmed] }
            let prefix = String(trimmed[cursor..<fullR.lowerBound])
            let inner = String(trimmed[innerR])
            variants = variants.flatMap { [$0 + prefix + inner, $0 + prefix] }
            cursor = fullR.upperBound
        }
        let suffix = String(trimmed[cursor...])
        return variants.map { $0 + suffix }
    }

    private static func isSpellingOrFormError(user: String, correct: String) -> Bool {
        guard !user.isEmpty, !correct.isEmpty else { return false }
        if user == correct { return true }

        let uUTF8 = user.utf8.count
        let cUTF8 = correct.utf8.count
        if uUTF8 == 2 && cUTF8 == 2 {
            let u0 = user.utf8[user.utf8.startIndex]
            let u1 = user.utf8[user.utf8.index(after: user.utf8.startIndex)]
            let c0 = correct.utf8[correct.utf8.startIndex]
            let c1 = correct.utf8[correct.utf8.index(after: correct.utf8.startIndex)]
            if (u0 == 0x31 && c1 == 0x30 && u1 == c0 && u1 >= 0x33 && u1 <= 0x39)
                || (c0 == 0x31 && u1 == 0x30 && c1 == u0 && c1 >= 0x33 && c1 <= 0x39)
            { return true }
        } else if (5...9).contains(uUTF8) && (5...9).contains(cUTF8),
                  let uLast = user.utf8.last, (uLast == 0x79 || uLast == 0x6E),
                  teenTyMap[user] == correct
        { return true }

        let diff = abs(cUTF8 - uUTF8)
        if diff > 0 && diff <= 3 {
            let shorter = cUTF8 > uUTF8 ? user : correct
            let longer = cUTF8 > uUTF8 ? correct : user
            if inflectionSuffixes.contains(where: { $0.utf8.count == diff && longer.hasPrefix(shorter) && longer.hasSuffix($0) }) {
                return true
            }
        }

        if DataDomainUtil.isPureASCII(user) && DataDomainUtil.isPureASCII(correct) {
            guard uUTF8 >= 4 && cUTF8 >= 4 && abs(uUTF8 - cUTF8) <= 2 else { return false }
            var uCopy = user
            var cCopy = correct
            return uCopy.withUTF8 { uBuf in
                cCopy.withUTF8 { cBuf in
                    let dist = damerauLevenshteinAtMost2ASCII(uBuf, cBuf)
                    return dist == 1 || (dist == 2 && (uBuf[0] == cBuf[0] || (uBuf[0] == cBuf[1] && uBuf[1] == cBuf[0])))
                }
            }
        }

        let uc = Array(user)
        let cc = Array(correct)
        guard uc.count >= 4 && cc.count >= 4 && abs(uc.count - cc.count) <= 2 else { return false }
        let dist = osaDistanceChars(uc, cc)
        return dist == 1 || (dist == 2 && (uc[0] == cc[0] || (uc[0] == cc[1] && uc[1] == cc[0])))
    }

    /// Zero-heap O(m) Ukkonen-banded OSA / Damerau-Levenshtein distance capped at 2 for ASCII buffers.
    private static func damerauLevenshteinAtMost2ASCII(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int {
        var aStart = 0
        var aEnd = a.count
        var bStart = 0
        var bEnd = b.count
        let minLen = min(aEnd, bEnd)
        while aStart < minLen && a[aStart] == b[bStart] {
            aStart += 1
            bStart += 1
        }
        while aEnd > aStart && bEnd > bStart && a[aEnd - 1] == b[bEnd - 1] {
            aEnd -= 1
            bEnd -= 1
        }

        let m = aEnd - aStart
        let n = bEnd - bStart
        if m == 0 { return min(n, 3) }
        if n == 0 { return min(m, 3) }
        if abs(m - n) > 2 || m > maxEditDistanceLength || n > maxEditDistanceLength { return 3 }

        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 15) { buf in
            for k in 0..<15 { buf[k] = 3 }
            buf[7] = 0
            buf[8] = 1
            buf[9] = 2
            var ppOff = 0
            var pOff = 5
            var cOff = 10

            for i in 1...m {
                for k in 0..<5 { buf[cOff + k] = 3 }
                var rowMin = 3
                let ai = a[aStart + i - 1]
                let aiPrev: UInt8 = i > 1 ? a[aStart + i - 2] : 0
                for j in max(0, i - 2)...min(n, i + 2) {
                    let d = (j - i) + 2
                    let val: Int
                    if j == 0 {
                        val = i
                    } else {
                        let bj = b[bStart + j - 1]
                        var best = min(
                            buf[pOff + d] + (ai == bj ? 0 : 1),
                            (d < 4 ? buf[pOff + d + 1] : 3) + 1,
                            (d > 0 ? buf[cOff + d - 1] : 3) + 1
                        )
                        if i > 1 && j > 1 && ai == b[bStart + j - 2] && aiPrev == bj {
                            best = min(best, buf[ppOff + d] + 1)
                        }
                        val = best
                    }
                    if val < rowMin { rowMin = val }
                    buf[cOff + d] = val
                }
                if rowMin > 2 { return 3 }
                let nextC = ppOff
                ppOff = pOff
                pOff = cOff
                cOff = nextC
            }
            return min(3, buf[pOff + (n - m) + 2])
        }
    }

    private static func isUnicodeLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private static func isDistractorTrap(normalizedUser: String, transcriptExcerpt: String) -> Bool {
        guard !transcriptExcerpt.isEmpty else { return false }

        if DataDomainUtil.isPureASCII(normalizedUser) {
            let nLen = normalizedUser.utf8.count
            guard nLen >= 3, nLen <= maxEditDistanceLength else { return false }
            var uCopy = normalizedUser
            var tCopy = transcriptExcerpt
            let asciiOutcome: Bool? = uCopy.withUTF8 { uBuf in
                tCopy.withUTF8 { tBuf in
                    let tLen = tBuf.count
                    guard nLen <= tLen else { return false }
                    let firstLo = uBuf[0]
                    let firstHi = (firstLo >= 97 && firstLo <= 122) ? (firstLo &- 32) : firstLo
                    let limit = tLen - nLen
                    for i in 0...limit {
                        let tb = tBuf[i]
                        if tb >= 128 { return nil }
                        guard (tb == firstLo || tb == firstHi) && (i == 0 || !DataDomainUtil.isASCIIAlnum(tBuf[i - 1])) else {
                            continue
                        }
                        var matched = true
                        for j in 1..<nLen {
                            let cj = tBuf[i + j]
                            if cj >= 128 { return nil }
                            if DataDomainUtil.lowerASCII(cj) != uBuf[j] {
                                matched = false
                                break
                            }
                        }
                        if matched {
                            let afterIdx = i + nLen
                            if afterIdx == tLen { return true }
                            let afterByte = tBuf[afterIdx]
                            if afterByte >= 128 { return nil }
                            if !DataDomainUtil.isASCIIAlnum(afterByte) { return true }
                        }
                    }
                    return false
                }
            }
            if let asciiOutcome { return asciiOutcome }
        }

        guard normalizedUser.count >= 3, normalizedUser.count <= maxEditDistanceLength else { return false }
        let transcript = DataDomainUtil.trimWS(transcriptExcerpt)
        guard !transcript.isEmpty else { return false }
        var searchStart = transcript.startIndex
        while searchStart < transcript.endIndex,
              let range = transcript.range(of: normalizedUser, options: [.caseInsensitive], range: searchStart..<transcript.endIndex)
        {
            let beforeOK = range.lowerBound == transcript.startIndex
                || (transcript[..<range.lowerBound].unicodeScalars.last.map { !isUnicodeLetterOrNumber($0) } ?? true)
            let afterOK = range.upperBound == transcript.endIndex
                || (transcript[range.upperBound...].unicodeScalars.first.map { !isUnicodeLetterOrNumber($0) } ?? true)
            if beforeOK && afterOK { return true }
            guard range.lowerBound < transcript.endIndex else { break }
            searchStart = transcript.index(after: range.lowerBound)
        }
        return false
    }

    private static func osaDistanceChars(_ a: [Character], _ b: [Character]) -> Int {
        var aStart = 0
        var aEnd = a.count
        var bStart = 0
        var bEnd = b.count
        let minLen = min(aEnd, bEnd)
        while aStart < minLen && a[aStart] == b[bStart] {
            aStart += 1
            bStart += 1
        }
        while aEnd > aStart && bEnd > bStart && a[aEnd - 1] == b[bEnd - 1] {
            aEnd -= 1
            bEnd -= 1
        }
        let m = aEnd - aStart
        let n = bEnd - bStart
        if m == 0 { return n }
        if n == 0 { return m }

        if m > maxEditDistanceLength || n > maxEditDistanceLength {
            var mismatches = abs(m - n)
            for idx in 0..<min(m, n, maxEditDistanceLength) where a[aStart + idx] != b[bStart + idx] { mismatches += 1 }
            return max(mismatches, 3)
        }

        var prevPrev = [Int](repeating: 0, count: n + 1)
        var prev = [Int](0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            let ai = a[aStart + i - 1]
            let aiPrev = i > 1 ? a[aStart + i - 2] : ai
            for j in 1...n {
                let bj = b[bStart + j - 1]
                var best = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + (ai == bj ? 0 : 1))
                if i > 1 && j > 1 && ai == b[bStart + j - 2] && aiPrev == bj {
                    best = min(best, prevPrev[j - 2] + 1)
                }
                curr[j] = best
            }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }
        return prev[n]
    }
}
