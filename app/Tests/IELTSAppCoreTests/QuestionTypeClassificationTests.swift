import XCTest
import IELTSData

final class QuestionTypeClassificationTests: XCTestCase {
    // MARK: - canonicalizeBaseType

    func testCanonicalizeBaseTypeMapsAllNineCanonicalTypesAndAliases() {
        let cases: [(raw: String, expected: String)] = [
            // tfng
            ("tfng", "tfng"),
            ("ynng", "tfng"),
            ("true_false_not_given", "tfng"),
            ("yes_no_not_given", "tfng"),
            ("  TFNG \n", "tfng"),
            // heading
            ("heading", "heading"),
            ("headings", "heading"),
            ("list_of_headings", "heading"),
            // summary_word_bank
            ("summary_word_bank", "summary_word_bank"),
            ("word_bank", "summary_word_bank"),
            // matching
            ("matching", "matching"),
            ("match", "matching"),
            ("choice_filling", "matching"),
            ("reading_choice_filling", "matching"),
            ("listening_choice_filling", "matching"),
            ("listening_matching", "matching"),
            ("feature_matching", "matching"),
            ("info_matching", "matching"),
            ("paragraph_matching", "matching"),
            // multi_mcq
            ("multi_mcq", "multi_mcq"),
            ("multiple_selection", "multi_mcq"),
            ("reading_multi_choice", "multi_mcq"),
            ("listening_multi_choice", "multi_mcq"),
            ("multi_choice", "multi_mcq"),
            // mcq
            ("mcq", "mcq"),
            ("single_choice", "mcq"),
            ("multiple_choice", "mcq"),
            ("reading_single_choice", "mcq"),
            ("listening_single_choice", "mcq"),
            // gap_fill
            ("gap_fill", "gap_fill"),
            ("gap_filling", "gap_fill"),
            ("listening_gap_filling", "gap_fill"),
            ("reading_gap_filling", "gap_fill"),
            ("listening_table", "gap_fill"),
            ("reading_table", "gap_fill"),
            ("fill", "gap_fill"),
            ("completion", "gap_fill"),
            ("summary", "gap_fill"),
            ("sentence_completion", "gap_fill"),
            ("note_completion", "gap_fill"),
            ("table_completion", "gap_fill"),
            ("flowchart", "gap_fill"),
            // map
            ("map", "map"),
            ("map_labeling", "map"),
            ("listening_map", "map"),
            ("diagram", "map"),
            // short_answer
            ("short_answer", "short_answer"),
        ]

        for entry in cases {
            XCTAssertEqual(
                ObjectiveMaterialNormalizer.canonicalizeBaseType(entry.raw),
                entry.expected,
                "Unexpected canonical type for raw input '\(entry.raw)'"
            )
        }
    }

    func testCanonicalizeBaseTypeUnifiesFourDriftedKoolearnAliases() {
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("reading_table"), "gap_fill")
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("listening_choice_filling"), "matching")
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("listening_matching"), "matching")
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("listening_map"), "map")
    }

    func testCanonicalizeBaseTypeHandlesEmptyAndUnknownInputs() {
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType(""), "")
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("   \t\n "), "")
        XCTAssertEqual(ObjectiveMaterialNormalizer.canonicalizeBaseType("  Custom_Type "), "custom_type")
    }

    // MARK: - inferRefinedQuestionType Keyword Rules & Special Cases

    func testInferRefinedQuestionTypeDetectsAllCanonicalTypesFromText() {
        let cases: [(text: String, expected: String)] = [
            ("Write TRUE if the statement agrees with the information.", "tfng"),
            ("Do the following statements agree with the claims of the writer?", "tfng"),
            ("Choose the correct heading for each section from the list of headings below.", "heading"),
            ("Choose TWO letters, A-E.", "multi_mcq"),
            ("Which THREE of the following are mentioned by the speaker?", "multi_mcq"),
            ("Complete the summary using the list of words, A-G, below.", "summary_word_bank"),
            ("Complete the summary below. Write the correct letter, A-H, in boxes 1-4.", "summary_word_bank"),
            ("Label the map below. Write the correct letter, A-H.", "map"),
            ("Label the plan below.", "map"),
            ("Label the diagram below.", "map"),
            ("Match each statement with the correct researcher, A-D.", "matching"),
            ("Which paragraph contains the following information?", "matching"),
            ("Choose your answers from the box and write the correct letter next to Questions 1-5.", "matching"),
            ("Select options from the box and write the correct letter in boxes 1-4.", "matching"),
            ("Choose the correct letter, A, B, C or D.", "mcq"),
            ("Answer the questions below. Choose NO MORE THAN TWO WORDS.", "short_answer"),
            ("Complete the notes below. Write ONE WORD ONLY for each answer.", "gap_fill"),
            ("Complete the table below.", "gap_fill"),
            ("Complete the flow-chart below.", "gap_fill"),
        ]

        for entry in cases {
            XCTAssertEqual(
                ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                    rawType: "",
                    questionText: entry.text
                ),
                entry.expected,
                "Failed to infer '\(entry.expected)' from text: \(entry.text)"
            )
        }
    }

    func testInferRefinedQuestionTypeCollapsesWhitespaceBeforeMatching() {
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "Choose\n  the\tcorrect\u{00A0}heading   for each paragraph."
            ),
            "heading"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "Complete\n  the   summary below.\nWrite   the\tcorrect letter."
            ),
            "summary_word_bank"
        )
    }

    // MARK: - Priority Cascade Precedence

    func testInferRefinedQuestionTypeEnforcesPriorityCascade() {
        // tfng rawType exits early even if text contains heading/multi_mcq phrases.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "yes_no_not_given",
                questionText: "List of headings. Choose TWO letters. Label the map."
            ),
            "tfng"
        )

        // tfng text beats heading rawType and heading text.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "heading",
                questionText: "Do the following statements agree? List of headings."
            ),
            "tfng"
        )

        // heading beats multi_mcq.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "multi_mcq",
                questionText: "Choose the correct heading for each section."
            ),
            "heading"
        )

        // multi_mcq (including mcq with answerCount >= 2) beats summary_word_bank.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "mcq",
                questionText: "Complete the summary using the list of words.",
                answerCount: 2
            ),
            "multi_mcq"
        )

        // summary_word_bank beats map, matching, and gap_fill ("complete the summary").
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "gap_fill",
                questionText: "Complete the summary using words from the box. Label the map."
            ),
            "summary_word_bank"
        )

        // map beats matching and mcq ("write the correct letter" / "choose the correct letter").
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "listening_map",
                questionText: "Choose the correct letter, A-G, next to Questions 11-15."
            ),
            "map"
        )

        // matching beats mcq and gap_fill.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "listening_matching",
                questionText: "Choose the correct letter and complete the notes."
            ),
            "matching"
        )

        // mcq beats short_answer and gap_fill.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "reading_single_choice",
                questionText: "Answer the questions below. Complete the notes."
            ),
            "mcq"
        )

        // short_answer beats gap_fill ("no more than").
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "reading_table",
                questionText: "Answer the questions below. Write NO MORE THAN THREE WORDS."
            ),
            "short_answer"
        )
    }

    // MARK: - Empty Text & Fallback Behavior

    func testInferRefinedQuestionTypeEmptyTextAndFallbacks() {
        let sampleOptions = [
            QuestionOption(key: "A", text: "Option A"),
            QuestionOption(key: "B", text: "Option B"),
        ]

        // Empty text with known canonical/aliased raw types.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(rawType: "listening_map", questionText: ""),
            "map"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(rawType: "reading_table", questionText: "   \n\t "),
            "gap_fill"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(rawType: "listening_choice_filling", questionText: ""),
            "matching"
        )

        // Empty text upgrades mcq to multi_mcq when answerCount >= 2.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "single_choice",
                questionText: "",
                options: sampleOptions,
                answerCount: 2
            ),
            "multi_mcq"
        )

        // Empty text with unknown non-empty rawType preserves normalized rawType.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "  Custom_Raw ",
                questionText: "",
                options: sampleOptions,
                answerCount: 2
            ),
            "custom_raw"
        )

        // Empty text and empty rawType falls back to options + answerCount.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "",
                options: [],
                answerCount: 1
            ),
            ""
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "",
                options: sampleOptions,
                answerCount: 1
            ),
            "mcq"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "",
                options: sampleOptions,
                answerCount: 2
            ),
            "multi_mcq"
        )

        // Non-empty unrecognized text with empty rawType also falls back to options + answerCount.
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "What does the speaker say about the museum?",
                options: sampleOptions,
                answerCount: 1
            ),
            "mcq"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "What does the speaker say about the museum?",
                options: sampleOptions,
                answerCount: 3
            ),
            "multi_mcq"
        )
        XCTAssertEqual(
            ObjectiveMaterialNormalizer.inferRefinedQuestionType(
                rawType: "",
                questionText: "What does the speaker say about the museum?",
                options: [],
                answerCount: 1
            ),
            ""
        )
    }
}
