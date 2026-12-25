import Foundation
import XCTest
import IELTSData

final class Swift612CompatibilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-swift612-compat-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    func testNonASCIIRenderAttributedSpansPreserveExactRangesAndIntents() {
        let cases: [(original: String, revised: String)] = [
            ("Café résumé naïve words", "Café summary experienced words"),
            ("雅思 写作 练习 很重要", "雅思 写作 复盘 非常重要"),
            ("Prefix 🌍 naïve suffix", "Prefix 🌎 experienced suffix"),
        ]

        for testCase in cases {
            WritingInlineDiffEngine.clearCache()
            let direct = WritingInlineDiffEngine.attributedSentence(
                original: testCase.original,
                revised: testCase.revised
            )
            WritingInlineDiffEngine.clearCache()
            let segments = WritingInlineDiffEngine.diffSentence(
                original: testCase.original,
                revised: testCase.revised
            )
            let fromCachedSegments = WritingInlineDiffEngine.attributedSentence(
                original: testCase.original,
                revised: testCase.revised
            )

            XCTAssertEqual(direct, fromCachedSegments)
            let expectedText = segments.map(\.text).joined()
            XCTAssertEqual(String(direct.characters), expectedText)

            let expectedRemoved = segments.filter { $0.kind == .removed }.map(\.text).joined()
            let expectedAdded = segments.filter { $0.kind == .added }.map(\.text).joined()
            let expectedUnchanged = segments.filter { $0.kind == .unchanged }.map(\.text).joined()

            var actualRemoved = ""
            var actualAdded = ""
            var actualUnchanged = ""
            for run in direct.runs {
                let slice = String(direct[run.range].characters)
                if run.inlinePresentationIntent == .strikethrough {
                    actualRemoved.append(slice)
                } else if run.inlinePresentationIntent == .stronglyEmphasized {
                    actualAdded.append(slice)
                } else {
                    actualUnchanged.append(slice)
                }
            }

            XCTAssertEqual(actualRemoved, expectedRemoved)
            XCTAssertEqual(actualAdded, expectedAdded)
            XCTAssertEqual(actualUnchanged, expectedUnchanged)
            XCTAssertFalse(expectedRemoved.isEmpty)
            XCTAssertFalse(expectedAdded.isEmpty)
        }

        let originalWithNonASCII = "学生在 Café 中练习 résumé 写作。"
        let fixes = [
            WritingInlineFix(originalSlice: "résumé", replacement: "summary", category: .lexical),
            WritingInlineFix(originalSlice: "练习", replacement: "精练", category: .lexical),
        ]
        WritingInlineDiffEngine.clearCache()
        let directFix = WritingInlineDiffEngine.attributedSentence(original: originalWithNonASCII, fixes: fixes)
        WritingInlineDiffEngine.clearCache()
        let fixSegments = WritingInlineDiffEngine.diffSegments(original: originalWithNonASCII, fixes: fixes)
        let cachedFix = WritingInlineDiffEngine.attributedSentence(original: originalWithNonASCII, fixes: fixes)

        XCTAssertEqual(directFix, cachedFix)
        XCTAssertEqual(String(directFix.characters), fixSegments.map(\.text).joined())
    }

    func testQuestionGroupsRichnessPreservesRicherGroupsAndUpgradesWhenRicher() throws {
        let dbURL = tempDir.appendingPathComponent("question_groups_richness.db")
        let db = try DatabaseManager(path: dbURL.path)

        let richGroup = QuestionGroup(
            groupIndex: 1,
            qStart: 1,
            qEnd: 3,
            questionType: "mcq",
            instruction: "Choose the correct letter, A, B or C.",
            sharedStem: "Which feature is described in the passage?",
            options: [
                QuestionOption(key: "A", text: "Solar panels"),
                QuestionOption(key: "B", text: "Wind turbines"),
                QuestionOption(key: "C", text: "Hydro power"),
            ],
            imageUrls: ["https://example.com/diagram.png"],
            imageLocalPaths: ["attachments/images/diagram.png"]
        )

        let draft = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .reading,
            testName: "Richness Scoring Test",
            rawScore: 1,
            bandScore: nil,
            partBreakdown: ["1": 1],
            items: [
                CapturedQuestionDraft(
                    qNum: 1,
                    part: 1,
                    questionType: "mcq",
                    questionText: "Q1",
                    userAnswer: "A",
                    correctAnswer: "A",
                    isCorrect: true,
                    groupIndex: 1
                ),
            ],
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=9910",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Passage 1",
                    questionGroups: [richGroup]
                ),
            ]
        ))

        let logId = try db.saveCaptureDraft(draft)

        // Upserting a poorer group (no options, no images, short instruction) must keep the richer existing group.
        let poorerGroup = QuestionGroup(
            groupIndex: 1,
            qStart: 1,
            qEnd: 3,
            questionType: "mcq",
            instruction: "Choose A-C."
        )
        try db.upsertPracticeMaterials(
            logId: logId,
            materials: [PracticeMaterialDraft(part: 1, title: "Passage 1", questionGroups: [poorerGroup])]
        )

        let afterPoorer = try db.fetchPracticeMaterials(logId: logId)
        XCTAssertEqual(afterPoorer.count, 1)
        XCTAssertEqual(afterPoorer[0].questionGroups.count, 1)
        XCTAssertEqual(afterPoorer[0].questionGroups[0].options.count, 3)
        XCTAssertEqual(afterPoorer[0].questionGroups[0].instruction, richGroup.instruction)
        XCTAssertEqual(afterPoorer[0].questionGroups[0].sharedStem, richGroup.sharedStem)
        XCTAssertEqual(afterPoorer[0].questionGroups[0].imageLocalPaths, richGroup.imageLocalPaths)

        // Upserting an even richer group (more options and longer stem/instruction, plus imageUrls) must replace it,
        // while preserving existing local image paths as fallback when omitted.
        let richerIncoming = QuestionGroup(
            groupIndex: 1,
            qStart: 1,
            qEnd: 3,
            questionType: "mcq",
            instruction: "Choose the correct letter, A, B, C, D or E for questions 1-3.",
            sharedStem: "Which renewable energy feature is described in detail in the passage?",
            options: [
                QuestionOption(key: "A", text: "Solar panels"),
                QuestionOption(key: "B", text: "Wind turbines"),
                QuestionOption(key: "C", text: "Hydro power"),
                QuestionOption(key: "D", text: "Geothermal"),
                QuestionOption(key: "E", text: "Tidal"),
            ],
            imageUrls: [
                "https://example.com/diagram.png",
                "https://example.com/diagram-2.png",
                "https://example.com/diagram-3.png",
            ],
            imageLocalPaths: nil
        )
        try db.upsertPracticeMaterials(
            logId: logId,
            materials: [PracticeMaterialDraft(part: 1, title: "Passage 1", questionGroups: [richerIncoming])]
        )

        let afterRicher = try db.fetchPracticeMaterials(logId: logId)
        XCTAssertEqual(afterRicher.count, 1)
        XCTAssertEqual(afterRicher[0].questionGroups.count, 1)
        XCTAssertEqual(afterRicher[0].questionGroups[0].options.count, 5)
        XCTAssertEqual(afterRicher[0].questionGroups[0].instruction, richerIncoming.instruction)
        XCTAssertEqual(afterRicher[0].questionGroups[0].imageUrls, richerIncoming.imageUrls)
        XCTAssertEqual(afterRicher[0].questionGroups[0].imageLocalPaths, richGroup.imageLocalPaths)
    }

    func testErrorClassifierASCIITrimBytesExactMaskBehavior() {
        let expectedLowTrimBytes: [UInt8] = [
            9, 10, 11, 12, 13,
            32, 33, 34, 35, 37, 38, 39,
            40, 41, 42, 44, 45, 46, 47,
            58, 59, 63,
        ]
        for byte in expectedLowTrimBytes {
            let ch = String(UnicodeScalar(byte))
            XCTAssertTrue(
                ErrorClassifier.answersMatch(userAnswer: "\(ch)library\(ch)", correctAnswer: "library"),
                "Expected ASCII byte \(byte) to be trimmed"
            )
        }

        // Verify high-mask trim bytes as well.
        let expectedHighTrimBytes: [UInt8] = [64, 91, 92, 93, 95, 123, 125]
        for byte in expectedHighTrimBytes {
            let ch = String(UnicodeScalar(byte))
            XCTAssertTrue(
                ErrorClassifier.answersMatch(userAnswer: "\(ch)library\(ch)", correctAnswer: "library"),
                "Expected high ASCII byte \(byte) to be trimmed"
            )
        }

        // Verify representative non-trim ASCII punctuation/symbol bytes are NOT trimmed.
        let nonTrimBytes: [UInt8] = [36, 43, 60, 61, 62, 94, 96, 124, 126]
        for byte in nonTrimBytes {
            let ch = String(UnicodeScalar(byte))
            XCTAssertFalse(
                ErrorClassifier.answersMatch(userAnswer: "\(ch)library", correctAnswer: "library"),
                "Expected ASCII byte \(byte) NOT to be trimmed"
            )
        }
    }
}
