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

public enum ReviewVerificationEngine {
    private static let clozeEdgeTrimSet = CharacterSet(charactersIn: ".,;:!?\"'()[]")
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

    private static let ourTails = [
        "ourhoods", "ourhood", "ourites", "ourite", "ourable", "ouring", "ourful",
        "ourless", "ourous", "ourally", "oural", "oured", "ours", "our",
    ]
    private static let iseTails = ["isations", "isation", "isable", "ising", "ised", "ises", "iser", "isers", "ise"]
    private static let yseTails = ["ysing", "ysed", "yses", "yse"]

    public static func canonicalizeEnglishSpelling(_ rawWord: String) -> String {
        var w = rawWord.lowercased()
        guard !w.isEmpty else { return "" }
        if let exact = exactUKToUSSpellingMap[w] { return exact }
        for pair in classicalDigraphPrefixes where w.hasPrefix(pair.uk) {
            w = pair.us + String(w.dropFirst(pair.uk.count))
            break
        }
        if !ourExceptions.contains(w) {
            for tail in ourTails where w.hasSuffix(tail) && w.count > tail.count + 1 {
                w = String(w.dropLast(tail.count)) + "or" + String(tail.dropFirst(3))
                break
            }
        }
        for tail in iseTails where w.hasSuffix(tail) && w.count > tail.count + 1 {
            w = String(w.dropLast(tail.count)) + "iz" + String(tail.dropFirst(2))
            break
        }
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
