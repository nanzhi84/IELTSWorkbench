import Foundation

public struct ClozeBlankEvaluation: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let userInput: String
    public let normalizedInput: String
    public let expectedAnswer: String
    public let matchedAcceptedAnswer: String?
    public let isCorrect: Bool
    public let matchedViaSpellingEquivalence: Bool
    public let editDistance: Int
    public let diffSegments: [AnswerDiffSegment]

    public init(
        index: Int,
        userInput: String,
        normalizedInput: String,
        expectedAnswer: String,
        matchedAcceptedAnswer: String? = nil,
        isCorrect: Bool,
        matchedViaSpellingEquivalence: Bool = false,
        editDistance: Int = 0,
        diffSegments: [AnswerDiffSegment] = []
    ) {
        self.index = index
        self.userInput = userInput
        self.normalizedInput = normalizedInput
        self.expectedAnswer = expectedAnswer
        self.matchedAcceptedAnswer = matchedAcceptedAnswer
        self.isCorrect = isCorrect
        self.matchedViaSpellingEquivalence = matchedViaSpellingEquivalence
        self.editDistance = editDistance
        self.diffSegments = diffSegments
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case userInput = "user_input"
        case normalizedInput = "normalized_input"
        case expectedAnswer = "expected_answer"
        case matchedAcceptedAnswer = "matched_accepted_answer"
        case isCorrect = "is_correct"
        case matchedViaSpellingEquivalence = "matched_via_spelling_equivalence"
        case editDistance = "edit_distance"
        case diffSegments = "diff_segments"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index)
        try c.encode(userInput, forKey: .userInput)
        try c.encode(normalizedInput, forKey: .normalizedInput)
        try c.encode(expectedAnswer, forKey: .expectedAnswer)
        try c.encOrNil(matchedAcceptedAnswer, forKey: .matchedAcceptedAnswer)
        try c.encode(isCorrect, forKey: .isCorrect)
        try c.encode(matchedViaSpellingEquivalence, forKey: .matchedViaSpellingEquivalence)
        try c.encode(editDistance, forKey: .editDistance)
        try c.encode(diffSegments, forKey: .diffSegments)
    }
}

public struct ClozeDrillEvaluation: Codable, Hashable, Sendable {
    public let passed: Bool
    public let correctBlanks: Int
    public let totalBlanks: Int
    public let blankResults: [ClozeBlankEvaluation]
    public let failReason: String?
    public let evalMs: Double

    public init(
        passed: Bool,
        correctBlanks: Int,
        totalBlanks: Int,
        blankResults: [ClozeBlankEvaluation],
        failReason: String? = nil,
        evalMs: Double
    ) {
        self.passed = passed
        self.correctBlanks = correctBlanks
        self.totalBlanks = totalBlanks
        self.blankResults = blankResults
        self.failReason = failReason
        self.evalMs = evalMs
    }

    private enum CodingKeys: String, CodingKey {
        case passed
        case correctBlanks = "correct_blanks"
        case totalBlanks = "total_blanks"
        case blankResults = "blank_results"
        case failReason = "fail_reason"
        case evalMs = "eval_ms"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(passed, forKey: .passed)
        try c.encode(correctBlanks, forKey: .correctBlanks)
        try c.encode(totalBlanks, forKey: .totalBlanks)
        try c.encode(blankResults, forKey: .blankResults)
        try c.encOrNil(failReason, forKey: .failReason)
        try c.encode(evalMs, forKey: .evalMs)
    }
}

public enum SpokenHighlightKind: String, Codable, Hashable, Sendable {
    case plain
    case requiredMatched = "required_matched"
    case forbiddenHit = "forbidden_hit"
}

public struct SpokenHighlightSegment: Codable, Hashable, Sendable {
    public let text: String
    public let kind: SpokenHighlightKind

    public init(text: String, kind: SpokenHighlightKind) {
        self.text = text
        self.kind = kind
    }
}

public struct SpokenGroupMatchResult: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { groupIndex }
    public let groupIndex: Int
    public let label: String
    public let isMatched: Bool
    public let matchedPhrase: String?
    public let acceptedPhrases: [String]

    public init(
        groupIndex: Int,
        label: String,
        isMatched: Bool,
        matchedPhrase: String? = nil,
        acceptedPhrases: [String]
    ) {
        self.groupIndex = groupIndex
        self.label = label
        self.isMatched = isMatched
        self.matchedPhrase = matchedPhrase
        self.acceptedPhrases = acceptedPhrases
    }

    private enum CodingKeys: String, CodingKey {
        case label
        case groupIndex = "group_index"
        case isMatched = "is_matched"
        case matchedPhrase = "matched_phrase"
        case acceptedPhrases = "accepted_phrases"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(groupIndex, forKey: .groupIndex)
        try c.encode(label, forKey: .label)
        try c.encode(isMatched, forKey: .isMatched)
        try c.encOrNil(matchedPhrase, forKey: .matchedPhrase)
        try c.encode(acceptedPhrases, forKey: .acceptedPhrases)
    }
}

public struct SpokenForbiddenHit: Codable, Hashable, Sendable {
    public let pattern: String
    public let reason: String
    public let matchedText: String

    public init(pattern: String, reason: String, matchedText: String) {
        self.pattern = pattern
        self.reason = reason
        self.matchedText = matchedText
    }

    private enum CodingKeys: String, CodingKey {
        case pattern, reason
        case matchedText = "matched_text"
    }
}

public struct SpokenShortAnswerEvaluation: Codable, Hashable, Sendable {
    public let passed: Bool
    public let transcript: String
    public let normalizedTranscript: String
    public let wordCount: Int
    public let minWordCount: Int
    public let meetsMinWordCount: Bool
    public let groupResults: [SpokenGroupMatchResult]
    public let matchedRequiredLabels: [String]
    public let missingRequiredGroups: [SpokenRequiredGroup]
    public let forbiddenHits: [SpokenForbiddenHit]
    public let highlightSegments: [SpokenHighlightSegment]
    public let failReason: String?
    public let evalMs: Double

    public init(
        passed: Bool,
        transcript: String,
        normalizedTranscript: String,
        wordCount: Int,
        minWordCount: Int,
        meetsMinWordCount: Bool,
        groupResults: [SpokenGroupMatchResult],
        matchedRequiredLabels: [String],
        missingRequiredGroups: [SpokenRequiredGroup],
        forbiddenHits: [SpokenForbiddenHit],
        highlightSegments: [SpokenHighlightSegment],
        failReason: String? = nil,
        evalMs: Double
    ) {
        self.passed = passed
        self.transcript = transcript
        self.normalizedTranscript = normalizedTranscript
        self.wordCount = wordCount
        self.minWordCount = minWordCount
        self.meetsMinWordCount = meetsMinWordCount
        self.groupResults = groupResults
        self.matchedRequiredLabels = matchedRequiredLabels
        self.missingRequiredGroups = missingRequiredGroups
        self.forbiddenHits = forbiddenHits
        self.highlightSegments = highlightSegments
        self.failReason = failReason
        self.evalMs = evalMs
    }

    private enum CodingKeys: String, CodingKey {
        case passed, transcript
        case normalizedTranscript = "normalized_transcript"
        case wordCount = "word_count"
        case minWordCount = "min_word_count"
        case meetsMinWordCount = "meets_min_word_count"
        case groupResults = "group_results"
        case matchedRequiredLabels = "matched_required_labels"
        case missingRequiredGroups = "missing_required_groups"
        case forbiddenHits = "forbidden_hits"
        case highlightSegments = "highlight_segments"
        case failReason = "fail_reason"
        case evalMs = "eval_ms"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(passed, forKey: .passed)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(normalizedTranscript, forKey: .normalizedTranscript)
        try c.encode(wordCount, forKey: .wordCount)
        try c.encode(minWordCount, forKey: .minWordCount)
        try c.encode(meetsMinWordCount, forKey: .meetsMinWordCount)
        try c.encode(groupResults, forKey: .groupResults)
        try c.encode(matchedRequiredLabels, forKey: .matchedRequiredLabels)
        try c.encode(missingRequiredGroups, forKey: .missingRequiredGroups)
        try c.encode(forbiddenHits, forKey: .forbiddenHits)
        try c.encode(highlightSegments, forKey: .highlightSegments)
        try c.encOrNil(failReason, forKey: .failReason)
        try c.encode(evalMs, forKey: .evalMs)
    }
}

public enum ReviewVerificationEngine {
    private static let clozeEdgeTrimSet = CharacterSet(charactersIn: ".,;:!?\"'()[]")
    private static let spokenRawWordRegex = DataDomainUtil.rx(#"[A-Za-z0-9]+(?:['’‘][A-Za-z0-9]+)*"#)
    private static let alphaWordRegex = DataDomainUtil.rx(#"[A-Za-z]+"#)

    private static let exactUKToUSSpellingMap: [String: String] = {
        let pairs = """
            centre:center centres:centers centred:centered centring:centering
            theatre:theater theatres:theaters
            metre:meter metres:meters kilometre:kilometer kilometres:kilometers
            centimetre:centimeter centimetres:centimeters millimetre:millimeter millimetres:millimeters
            litre:liter litres:liters millilitre:milliliter millilitres:milliliters
            fibre:fiber fibres:fibers calibre:caliber sombre:somber meagre:meager
            lustre:luster spectre:specter sabre:saber
            manoeuvre:maneuver manoeuvres:maneuvers manoeuvred:maneuvered manoeuvring:maneuvering
            travelled:traveled travelling:traveling traveller:traveler travellers:travelers
            cancelled:canceled cancelling:canceling
            labelled:labeled labelling:labeling
            modelled:modeled modelling:modeling
            counselled:counseled counselling:counseling counsellor:counselor counsellors:counselors
            fuelled:fueled fuelling:fueling
            levelled:leveled levelling:leveling
            marvelled:marveled marvelling:marveling marvellous:marvelous
            quarrelled:quarreled quarrelling:quarreling
            signalled:signaled signalling:signaling
            totalled:totaled totalling:totaling
            tunnelled:tunneled tunnelling:tunneling
            jewellery:jewelry woollen:woolen
            fulfil:fulfill fulfils:fulfills fulfilment:fulfillment
            enrol:enroll enrols:enrolls enrolment:enrollment enrolments:enrollments
            skilful:skillful skilfully:skillfully wilful:willful wilfully:willfully
            instalment:installment instalments:installments
            catalogue:catalog catalogues:catalogs catalogued:cataloged cataloguing:cataloging
            dialogue:dialog dialogues:dialogs monologue:monolog monologues:monologs
            analogue:analog analogues:analogs prologue:prolog epilogue:epilog
            practise:practice practises:practices practised:practiced practising:practicing
            defence:defense defences:defenses offence:offense offences:offenses
            pretence:pretense pretences:pretenses
            licence:license licences:licenses licenced:licensed licencing:licensing
            programme:program programmes:programs
            judgement:judgment judgements:judgments
            acknowledgement:acknowledgment acknowledgements:acknowledgments
            ageing:aging enquiry:inquiry enquiries:inquiries enquire:inquire enquired:inquired enquiring:inquiring
            artefact:artifact artefacts:artifacts
            sceptic:skeptic sceptics:skeptics sceptical:skeptical scepticism:skepticism
            plough:plow ploughs:plows ploughed:plowed ploughing:plowing
            mould:mold moulds:molds moulded:molded moulding:molding mouldy:moldy
            grey:gray greys:grays greyish:grayish
            tyre:tire tyres:tires kerb:curb kerbs:curbs cheque:check cheques:checks
            aluminium:aluminum aeroplane:airplane aeroplanes:airplanes
            pyjamas:pajamas doughnut:donut doughnuts:donuts
            cosy:cozy cosier:cozier cosiest:coziest
            sulphur:sulfur foetus:fetus oestrogen:estrogen oesophagus:esophagus
            paediatric:pediatric paediatrics:pediatrics paediatrician:pediatrician
            archaeology:archeology archaeological:archeological archaeologist:archeologist archaeologists:archeologists
            encyclopaedia:encyclopedia mediaeval:medieval anaemia:anemia anaesthetic:anesthetic
            diarrhoea:diarrhea haemorrhage:hemorrhage leukaemia:leukemia
            analyse:analyze analyses:analyzes analysed:analyzed analysing:analyzing
            paralyse:paralyze paralysed:paralyzed paralysing:paralyzing
            catalyse:catalyze catalysed:catalyzed catalysing:catalyzing
            """
        var map = [String: String](minimumCapacity: 192)
        for token in pairs.split(whereSeparator: \.isWhitespace) {
            let parts = token.split(separator: ":")
            if parts.count == 2 {
                map[String(parts[0])] = String(parts[1])
            }
        }
        return map
    }()

    private static let classicalDigraphPrefixes: [(uk: String, us: String)] = [
        ("anae", "ane"), ("paed", "ped"), ("haem", "hem"), ("leukaem", "leukem"),
        ("oestr", "estr"), ("oesoph", "esoph"), ("diarrhoe", "diarrhe"), ("archaeo", "archeo"),
        ("encyclopaed", "encycloped"), ("mediaev", "mediev"), ("foet", "fet"),
        ("orthopaed", "orthoped"), ("gynaec", "gynec"), ("aesthet", "esthet"), ("palae", "pale"),
    ]

    private static let ourExceptions: Set<String> = DataDomainUtil.wordSet("""
        flour flours scour scours scoured scouring devour devours devoured devouring
        contour contours detour detours velour troubadour downpour outpour
        """)

    private static let spokenContractionMap: [String: [String]] = [
        "don't": ["do", "not"],
        "i'm": ["i", "am"],
        "it's": ["it", "is"],
        "can't": ["can", "not"],
        "cannot": ["can", "not"],
        "won't": ["will", "not"],
        "we're": ["we", "are"],
        "they're": ["they", "are"],
        "you're": ["you", "are"],
        "isn't": ["is", "not"],
        "aren't": ["are", "not"],
        "wasn't": ["was", "not"],
        "weren't": ["were", "not"],
        "doesn't": ["does", "not"],
        "didn't": ["did", "not"],
        "haven't": ["have", "not"],
        "hasn't": ["has", "not"],
        "hadn't": ["had", "not"],
        "wouldn't": ["would", "not"],
        "couldn't": ["could", "not"],
        "shouldn't": ["should", "not"],
        "mustn't": ["must", "not"],
        "needn't": ["need", "not"],
        "shan't": ["shall", "not"],
        "i've": ["i", "have"],
        "you've": ["you", "have"],
        "we've": ["we", "have"],
        "they've": ["they", "have"],
        "i'll": ["i", "will"],
        "you'll": ["you", "will"],
        "he'll": ["he", "will"],
        "she'll": ["she", "will"],
        "it'll": ["it", "will"],
        "we'll": ["we", "will"],
        "they'll": ["they", "will"],
        "i'd": ["i", "would"],
        "you'd": ["you", "would"],
        "he'd": ["he", "would"],
        "she'd": ["she", "would"],
        "we'd": ["we", "would"],
        "they'd": ["they", "would"],
        "there's": ["there", "is"],
        "that's": ["that", "is"],
        "here's": ["here", "is"],
        "what's": ["what", "is"],
        "who's": ["who", "is"],
        "where's": ["where", "is"],
        "he's": ["he", "is"],
        "she's": ["she", "is"],
        "let's": ["let", "us"],
        "gonna": ["going", "to"],
        "wanna": ["want", "to"],
        "gotta": ["got", "to"],
    ]

    public static func canonicalizeEnglishSpelling(_ rawWord: String) -> String {
        var w = rawWord.lowercased()
        guard !w.isEmpty else { return "" }
        if let exact = exactUKToUSSpellingMap[w] { return exact }
        for pair in classicalDigraphPrefixes where w.hasPrefix(pair.uk) {
            w = pair.us + String(w.dropFirst(pair.uk.count))
            break
        }
        if !ourExceptions.contains(w) {
            let ourTails = [
                "ourhoods", "ourhood", "ourites", "ourite", "ourable", "ouring", "ourful",
                "ourless", "ourous", "ourally", "oural", "oured", "ours", "our",
            ]
            for tail in ourTails where w.hasSuffix(tail) && w.count > tail.count + 1 {
                w = String(w.dropLast(tail.count)) + "or" + String(tail.dropFirst(3))
                break
            }
        }
        let iseTails = ["isations", "isation", "isable", "ising", "ised", "ises", "iser", "isers", "ise"]
        for tail in iseTails where w.hasSuffix(tail) && w.count > tail.count + 1 {
            w = String(w.dropLast(tail.count)) + "iz" + String(tail.dropFirst(2))
            break
        }
        let yseTails = ["ysing", "ysed", "yses", "yse"]
        for tail in yseTails where w.hasSuffix(tail) && w.count > tail.count + 2 {
            w = String(w.dropLast(tail.count)) + "yz" + String(tail.dropFirst(2))
            break
        }
        return w
    }

    public static func normalizeClozeText(_ raw: String) -> String {
        DataDomainUtil.normalizeSmartQuotes(raw, includeDouble: true, includeDashes: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: clozeEdgeTrimSet)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    public static func canonicalizeClozePhrase(_ raw: String) -> String {
        let normalized = normalizeClozeText(raw)
        guard !normalized.isEmpty else { return "" }
        let matches = DataDomainUtil.matches(alphaWordRegex, in: normalized)
        guard !matches.isEmpty else { return normalized }
        var out = ""
        out.reserveCapacity(normalized.count)
        var cursor = normalized.startIndex
        for m in matches {
            guard let r = Range(m.range, in: normalized) else { continue }
            out.append(contentsOf: normalized[cursor..<r.lowerBound])
            out.append(canonicalizeEnglishSpelling(String(normalized[r])))
            cursor = r.upperBound
        }
        out.append(contentsOf: normalized[cursor...])
        return out
    }

    public static func evaluateCloze(
        _ payload: ClozeDrillPayload,
        answers: [String]
    ) -> ClozeDrillEvaluation {
        var map: [Int: String] = [:]
        map.reserveCapacity(answers.count)
        for (offset, value) in answers.enumerated() {
            map[offset + 1] = value
        }
        return evaluateCloze(payload, answersByBlankIndex: map)
    }

    public static func evaluateCloze(
        _ payload: ClozeDrillPayload,
        answersByBlankIndex: [Int: String]
    ) -> ClozeDrillEvaluation {
        let (core, elapsedMs) = ObsSignposter.drills.measure("evaluateCloze") { () -> (
            results: [ClozeBlankEvaluation], correctCount: Int, failReason: String?
        ) in
            let orderedBlanks = payload.blanks.sorted { $0.index < $1.index }
            var results: [ClozeBlankEvaluation] = []
            results.reserveCapacity(orderedBlanks.count)
            var correctCount = 0
            var emptyMissCount = 0
            var nonEmptyMissCount = 0

            for blank in orderedBlanks {
                let rawInput = answersByBlankIndex[blank.index] ?? ""
                let normInput = normalizeClozeText(rawInput)
                let canonInput = canonicalizeClozePhrase(normInput)
                let candidates = blank.effectiveAcceptedAnswers.isEmpty ? [blank.answer] : blank.effectiveAcceptedAnswers

                var matchedExact: String?
                var matchedSpelling: String?
                for cand in candidates {
                    let normCand = normalizeClozeText(cand)
                    if normInput == normCand && (!normCand.isEmpty || rawInput.trimmed.isEmpty) {
                        matchedExact = cand
                        break
                    }
                    if matchedSpelling == nil && !normInput.isEmpty && canonInput == canonicalizeClozePhrase(normCand) {
                        matchedSpelling = cand
                    }
                }

                if let hit = matchedExact ?? matchedSpelling {
                    correctCount += 1
                    let viaSpelling = (matchedExact == nil)
                    let segs: [AnswerDiffSegment] = normInput.isEmpty ? [] : [.init(text: normInput, kind: .matched)]
                    results.append(ClozeBlankEvaluation(
                        index: blank.index,
                        userInput: rawInput,
                        normalizedInput: normInput,
                        expectedAnswer: hit,
                        matchedAcceptedAnswer: hit,
                        isCorrect: true,
                        matchedViaSpellingEquivalence: viaSpelling,
                        editDistance: 0,
                        diffSegments: segs
                    ))
                } else {
                    if normInput.isEmpty { emptyMissCount += 1 } else { nonEmptyMissCount += 1 }
                    var bestCand = candidates.first ?? blank.answer
                    var bestNormCand = normalizeClozeText(bestCand)
                    var bestDist = levenshteinDistance(normInput, bestNormCand)
                    for cand in candidates.dropFirst() {
                        let normCand = normalizeClozeText(cand)
                        let dist = levenshteinDistance(normInput, normCand)
                        if dist < bestDist {
                            bestDist = dist
                            bestCand = cand
                            bestNormCand = normCand
                        }
                    }
                    let typedEval = StudyClipConsolidationEngine.evaluateTypedAnswer(
                        input: normInput, expected: bestNormCand
                    )
                    results.append(ClozeBlankEvaluation(
                        index: blank.index,
                        userInput: rawInput,
                        normalizedInput: normInput,
                        expectedAnswer: bestCand,
                        matchedAcceptedAnswer: nil,
                        isCorrect: false,
                        matchedViaSpellingEquivalence: false,
                        editDistance: bestDist,
                        diffSegments: typedEval.diffSegments
                    ))
                }
            }

            let total = orderedBlanks.count
            let passed = total > 0 && correctCount == total
            let failReason: String?
            if passed {
                failReason = nil
            } else if total == 0 {
                failReason = "no_blanks"
            } else if emptyMissCount > 0 && nonEmptyMissCount == 0 {
                failReason = "empty_input"
            } else if emptyMissCount > 0 && nonEmptyMissCount > 0 {
                failReason = "incomplete_and_mismatch"
            } else {
                failReason = "mismatch"
            }
            return (results, correctCount, failReason)
        }

        let total = core.results.count
        return ClozeDrillEvaluation(
            passed: total > 0 && core.correctCount == total,
            correctBlanks: core.correctCount,
            totalBlanks: total,
            blankResults: core.results,
            failReason: core.failReason,
            evalMs: roundMs(elapsedMs)
        )
    }

    private struct SpokenTokenSpan {
        let token: String
        let range: Range<String.Index>
    }

    public static func normalizeSpokenTokens(_ raw: String) -> [String] {
        tokenizeSpoken(raw).tokens.map(\.token)
    }

    private static func tokenizeSpoken(_ text: String) -> (wordCount: Int, tokens: [SpokenTokenSpan]) {
        guard !text.isEmpty else { return (0, []) }
        let rawWordCount = text.split(whereSeparator: \.isWhitespace).reduce(into: 0) { count, chunk in
            if chunk.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) {
                count += 1
            }
        }
        let matches = DataDomainUtil.matches(spokenRawWordRegex, in: text)
        guard !matches.isEmpty else { return (rawWordCount, []) }

        var expanded: [SpokenTokenSpan] = []
        expanded.reserveCapacity(matches.count + 4)
        for m in matches {
            guard let range = Range(m.range, in: text) else { continue }
            let lower = DataDomainUtil.normalizeSmartQuotes(
                String(text[range]), includeDouble: false, includeDashes: false
            ).lowercased()
            if let expansion = spokenContractionMap[lower] {
                for word in expansion {
                    expanded.append(SpokenTokenSpan(token: canonicalizeEnglishSpelling(word), range: range))
                }
            } else {
                let cleaned = lower.contains("'") ? lower.replacingOccurrences(of: "'", with: "") : lower
                if !cleaned.isEmpty {
                    expanded.append(SpokenTokenSpan(token: canonicalizeEnglishSpelling(cleaned), range: range))
                }
            }
        }
        return (rawWordCount, expanded)
    }

    internal static func containsContiguousTokens(_ haystack: [String], subTokens: [String]) -> Bool {
        guard !subTokens.isEmpty, subTokens.count <= haystack.count else { return false }
        let limit = haystack.count - subTokens.count
        for start in 0...limit {
            var allMatch = true
            for offset in 0..<subTokens.count where haystack[start + offset] != subTokens[offset] {
                allMatch = false
                break
            }
            if allMatch { return true }
        }
        return false
    }

    private static func findAllContiguousRanges(
        in tokens: [SpokenTokenSpan],
        subTokens: [String]
    ) -> [Range<String.Index>] {
        guard !subTokens.isEmpty, subTokens.count <= tokens.count else { return [] }
        var ranges: [Range<String.Index>] = []
        let limit = tokens.count - subTokens.count
        var start = 0
        while start <= limit {
            var allMatch = true
            for offset in 0..<subTokens.count where tokens[start + offset].token != subTokens[offset] {
                allMatch = false
                break
            }
            if allMatch {
                let lo = tokens[start].range.lowerBound
                let hi = tokens[start + subTokens.count - 1].range.upperBound
                ranges.append(lo..<hi)
                start += subTokens.count
            } else {
                start += 1
            }
        }
        return ranges
    }

    public static func evaluateSpokenShortAnswer(
        _ payload: SpokenShortAnswerPayload,
        transcript: String
    ) -> SpokenShortAnswerEvaluation {
        let (core, elapsedMs) = ObsSignposter.drills.measure("evaluateSpokenShortAnswer") { () -> (
            normalizedTranscript: String,
            wordCount: Int,
            meetsMinWordCount: Bool,
            groupResults: [SpokenGroupMatchResult],
            matchedLabels: [String],
            missingGroups: [SpokenRequiredGroup],
            forbiddenHits: [SpokenForbiddenHit],
            highlightSegments: [SpokenHighlightSegment],
            failReason: String?
        ) in
            let tokenized = tokenizeSpoken(transcript)
            let tokens = tokenized.tokens
            let wordCount = tokenized.wordCount
            let meetsMin = wordCount >= payload.minWordCount
            let normalizedTranscript = tokens.map(\.token).joined(separator: " ")

            var requiredHighlightRanges: [Range<String.Index>] = []
            var forbiddenHighlightRanges: [Range<String.Index>] = []

            var groupResults: [SpokenGroupMatchResult] = []
            var matchedLabels: [String] = []
            var missingGroups: [SpokenRequiredGroup] = []
            groupResults.reserveCapacity(payload.requiredGroups.count)

            for (gi, group) in payload.requiredGroups.enumerated() {
                let preparedPhrases = group.acceptedPhrases
                    .map { (phrase: $0, tokens: normalizeSpokenTokens($0)) }
                    .filter { !$0.tokens.isEmpty }
                    .sorted { $0.tokens.count > $1.tokens.count }

                var matchedPhrase: String?
                for candidate in preparedPhrases {
                    let hits = findAllContiguousRanges(in: tokens, subTokens: candidate.tokens)
                    if !hits.isEmpty {
                        if matchedPhrase == nil { matchedPhrase = candidate.phrase }
                        requiredHighlightRanges.append(contentsOf: hits)
                    }
                }
                if let matchedPhrase {
                    matchedLabels.append(group.label)
                    groupResults.append(SpokenGroupMatchResult(
                        groupIndex: gi,
                        label: group.label,
                        isMatched: true,
                        matchedPhrase: matchedPhrase,
                        acceptedPhrases: group.acceptedPhrases
                    ))
                } else {
                    missingGroups.append(group)
                    groupResults.append(SpokenGroupMatchResult(
                        groupIndex: gi,
                        label: group.label,
                        isMatched: false,
                        matchedPhrase: nil,
                        acceptedPhrases: group.acceptedPhrases
                    ))
                }
            }

            var forbiddenHits: [SpokenForbiddenHit] = []
            for item in payload.forbiddenPatterns {
                let patTokens = normalizeSpokenTokens(item.pattern)
                guard !patTokens.isEmpty else { continue }
                let hits = findAllContiguousRanges(in: tokens, subTokens: patTokens)
                if let firstRange = hits.first {
                    forbiddenHighlightRanges.append(contentsOf: hits)
                    forbiddenHits.append(SpokenForbiddenHit(
                        pattern: item.pattern,
                        reason: item.reason,
                        matchedText: String(transcript[firstRange])
                    ))
                }
            }

            let segments = buildSpokenHighlightSegments(
                transcript: transcript,
                requiredRanges: requiredHighlightRanges,
                forbiddenRanges: forbiddenHighlightRanges
            )

            let passed = meetsMin && missingGroups.isEmpty && forbiddenHits.isEmpty
            let failReason: String?
            if passed {
                failReason = nil
            } else if wordCount == 0 {
                failReason = "empty_transcript"
            } else {
                var reasons: [String] = []
                if !meetsMin { reasons.append("word_count_short") }
                if !missingGroups.isEmpty { reasons.append("missing_required") }
                if !forbiddenHits.isEmpty { reasons.append("forbidden_hit") }
                failReason = reasons.joined(separator: "+")
            }

            return (
                normalizedTranscript, wordCount, meetsMin, groupResults,
                matchedLabels, missingGroups, forbiddenHits, segments, failReason
            )
        }

        let passed = core.meetsMinWordCount && core.missingGroups.isEmpty && core.forbiddenHits.isEmpty
        return SpokenShortAnswerEvaluation(
            passed: passed,
            transcript: transcript,
            normalizedTranscript: core.normalizedTranscript,
            wordCount: core.wordCount,
            minWordCount: payload.minWordCount,
            meetsMinWordCount: core.meetsMinWordCount,
            groupResults: core.groupResults,
            matchedRequiredLabels: core.matchedLabels,
            missingRequiredGroups: core.missingGroups,
            forbiddenHits: core.forbiddenHits,
            highlightSegments: core.highlightSegments,
            failReason: core.failReason,
            evalMs: roundMs(elapsedMs)
        )
    }

    private static func buildSpokenHighlightSegments(
        transcript: String,
        requiredRanges: [Range<String.Index>],
        forbiddenRanges: [Range<String.Index>]
    ) -> [SpokenHighlightSegment] {
        guard !transcript.isEmpty else { return [] }
        if requiredRanges.isEmpty && forbiddenRanges.isEmpty {
            return [SpokenHighlightSegment(text: transcript, kind: .plain)]
        }

        var boundaries: [String.Index] = [transcript.startIndex, transcript.endIndex]
        boundaries.reserveCapacity((requiredRanges.count + forbiddenRanges.count) * 2 + 2)
        for r in requiredRanges {
            boundaries.append(r.lowerBound)
            boundaries.append(r.upperBound)
        }
        for r in forbiddenRanges {
            boundaries.append(r.lowerBound)
            boundaries.append(r.upperBound)
        }
        boundaries.sort()

        var uniqueBounds: [String.Index] = []
        uniqueBounds.reserveCapacity(boundaries.count)
        for idx in boundaries where uniqueBounds.last != idx {
            uniqueBounds.append(idx)
        }

        var segments: [SpokenHighlightSegment] = []
        for i in 0..<(uniqueBounds.count - 1) {
            let lo = uniqueBounds[i]
            let hi = uniqueBounds[i + 1]
            guard lo < hi else { continue }
            let kind: SpokenHighlightKind
            if forbiddenRanges.contains(where: { $0.lowerBound <= lo && hi <= $0.upperBound }) {
                kind = .forbiddenHit
            } else if requiredRanges.contains(where: { $0.lowerBound <= lo && hi <= $0.upperBound }) {
                kind = .requiredMatched
            } else {
                kind = .plain
            }
            let slice = String(transcript[lo..<hi])
            if let last = segments.last, last.kind == kind {
                segments[segments.count - 1] = SpokenHighlightSegment(text: last.text + slice, kind: kind)
            } else {
                segments.append(SpokenHighlightSegment(text: slice, kind: kind))
            }
        }
        return segments
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        let a = Array(lhs)
        let b = Array(rhs)
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            let chA = a[i - 1]
            for j in 1...n {
                let cost = (chA == b[j - 1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, min(curr[j - 1] + 1, prev[j - 1] + cost))
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }

    private static func roundMs(_ ms: Double) -> Double {
        guard ms.isFinite && ms >= 0 else { return 0 }
        return (ms * 1000.0).rounded() / 1000.0
    }
}
