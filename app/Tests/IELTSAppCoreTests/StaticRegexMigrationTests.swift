import AppKit
import Foundation
import IELTSData
import IELTSViews
import IELTSWeb
import SwiftUI
import XCTest

final class StaticRegexMigrationTests: XCTestCase {
    private var tempDir: URL!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-static-regex-migration")
        testDefaults = makeIsolatedUserDefaults(prefix: "io.github.nanzhi84.IELTSWorkbench.staticRegexTests")
    }

    @MainActor
    private func hostInOffscreenWindow<V: View>(
        _ rootView: V,
        size: CGSize
    ) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: -2400, y: -2400, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.layoutIfNeeded()
        return (window, hosting)
    }

    @MainActor
    private func collectSelectableTextStrings(in view: NSView) -> [String] {
        var texts: [String] = []
        if let textView = view as? ReviewSelectableNSTextView {
            texts.append(textView.string)
        }
        for subview in view.subviews {
            texts.append(contentsOf: collectSelectableTextStrings(in: subview))
        }
        return texts
    }

    @MainActor
    func testJSONFieldExtractionHandlesUnicodeEscapedQuotesAndPunctuation() async throws {
        let (controller, _, recorder, dbPath) = try IELTSTestSupport.makeControllerAndDB(
            in: tempDir,
            name: "json_regex_fields",
            userDefaults: testDefaults
        )
        var workerCompletedCount = 0
        controller.onAutoCaptureWorkerMetricsForTesting = { _ in
            workerCompletedCount += 1
        }

        let malformedUnicodeJSON = #"{"source_fingerprint" : "koolearn:阅读:\"剑18\"—Test 1", "attempt_group_id" : "ag_阅读_\"p1\"_2026", "payload": {"truncated""#
        controller.receiveAutoCaptureMessage(malformedUnicodeJSON)

        let firstDone = await IELTSTestSupport.waitUntil(timeout: 5.0) { workerCompletedCount >= 1 }
        XCTAssertTrue(firstDone, "Expected malformed JSON auto-capture worker to finish")
        _ = await recorder.flushNow()

        let rows: [(fingerprint: String?, attemptGroupID: String?)] = IELTSTestSupport.querySQL(
            at: dbPath,
            sql: "SELECT capture_fingerprint, attempt_group_id FROM obs_capture_runs ORDER BY id ASC;"
        ) { row in
            (row.optionalString(0), row.optionalString(1))
        }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].fingerprint, #"koolearn:阅读:"剑18"—Test 1"#)
        XCTAssertEqual(rows[0].attemptGroupID, #"ag_阅读_"p1"_2026"#)

        let malformedMissingFieldsJSON = #"{"other_field": "value", "payload": {"broken""#
        controller.receiveAutoCaptureMessage(malformedMissingFieldsJSON)

        let secondDone = await IELTSTestSupport.waitUntil(timeout: 5.0) { workerCompletedCount >= 2 }
        XCTAssertTrue(secondDone, "Expected second malformed JSON worker to finish")
        _ = await recorder.flushNow()

        let updatedRows: [(fingerprint: String?, attemptGroupID: String?)] = IELTSTestSupport.querySQL(
            at: dbPath,
            sql: "SELECT capture_fingerprint, attempt_group_id FROM obs_capture_runs ORDER BY id ASC;"
        ) { row in
            (row.optionalString(0), row.optionalString(1))
        }
        XCTAssertEqual(updatedRows.count, 2)
        XCTAssertNil(updatedRows[1].fingerprint)
    }

    @MainActor
    func testReviewRegexPipelinesPreserveRubricTFNGPoolBlanksCluesAndDiagnosisFormatting() async throws {
        let dbURL = tempDir.appending(component: "review_regex_migration.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        let groups: [QuestionGroup] = [
            QuestionGroup(
                groupIndex: 0,
                qStart: 1,
                qEnd: 2,
                questionType: "tfng",
                instruction: "Questions 1-2: Do the following statements agree with the information given in Reading Passage 1 (e.g. dates and names) ? Write your answers in boxes 1-2 (A-C, i-iv) on your answer sheet. TRUE if the statement agrees with the information FALSE if the statement contradicts the information NOT GIVEN if there is no information on this"
            ),
            QuestionGroup(
                groupIndex: 1,
                qStart: 3,
                qEnd: 3,
                questionType: "matching",
                instruction: "Questions 3: Match each finding with the correct person from the List of Researchers' Names below.",
                options: [QuestionOption(key: "A", text: "Dr. Café-Müller")]
            ),
            QuestionGroup(
                groupIndex: 2,
                qStart: 4,
                qEnd: 4,
                questionType: "heading",
                instruction: "Choose the correct heading for Section A from the",
                options: [QuestionOption(key: "i", text: "Early origins")]
            ),
            QuestionGroup(
                groupIndex: 3,
                qStart: 5,
                qEnd: 5,
                questionType: "gap_fill",
                instruction: "Questions 5: Complete the notes below.",
                sharedStem: "• Winter shelter uses 5 ____ for warmth."
            ),
            QuestionGroup(
                groupIndex: 4,
                qStart: 6,
                qEnd: 6,
                questionType: "gap_fill",
                instruction: "Questions 6: Complete the sentence below.",
                sharedStem: ""
            ),
        ]
        let groupsData = try JSONEncoder().encode(groups)
        let groupsJSON = try XCTUnwrap(String(data: groupsData, encoding: .utf8))
            .replacingOccurrences(of: "'", with: "''")

        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score) VALUES
            (1, '2026-12-28', 'reading', '剑18 Test 2 Passage 1', 0);

            INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json) VALUES
            (1, 1, 'Passage 1', '[]', '\(groupsJSON)');

            INSERT INTO question_items (
                log_id, q_num, part, question_type, question_text, user_answer, correct_answer,
                is_correct, agy_diagnosis, group_index
            ) VALUES
            (1, 1, 1, 'tfng', '1 Ancient maps used café symbols and punctuation. 2 Modern charts omit them.', 'FALSE', 'TRUE', 0, '', 0),
            (1, 2, 1, 'tfng', '1 Ancient maps used café symbols and punctuation. 2 Modern charts omit them.', 'TRUE', 'FALSE', 0, '答案：FALSE。原文明确指出（答案：FALSE）现代海图保留了该标记（注意：并非未提及）。', 0),
            (1, 3, 1, 'matching', '3 Study of naïve coastal currents ____', 'B', 'A', 0, '', 1),
            (1, 4, 1, 'heading', 'Questions 4: Choose the correct heading for Section A from the list of headings below. List of Headings i Early origins', 'ii', 'i', 0, '', 2),
            (1, 5, 1, 'gap_fill', 'Write ONE WORD for each answer. Winter shelter uses 5 ___ for warmth.', 'stone', 'timber', 0, '', 3),
            (1, 6, 1, 'gap_fill', 'Write ONE WORD for each answer. 6 ___ protects the café roof.', 'slate', 'thatch', 0, '', 4);
            """)

        let reviewView = ReviewView(
            databaseManager: db,
            selectedSegment: .constant(.reading),
            listeningErrorFilter: .constant(nil),
            readingErrorFilter: .constant(nil),
            refreshToken: 0,
            isActive: true,
            onDataMutated: {}
        )
        let (window, hosting) = hostInOffscreenWindow(reviewView, size: CGSize(width: 1100, height: 3400))
        defer { window.orderOut(nil) }

        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            hosting.layoutSubtreeIfNeeded()
            let texts = self.collectSelectableTextStrings(in: hosting)
            return texts.contains(where: { $0.contains("原文明确指出") })
                && texts.contains(where: { $0.contains("List of researchers' names") })
                && texts.contains(where: { $0.contains("5\u{00A0}________") })
        }
        let renderedTexts = collectSelectableTextStrings(in: hosting)
        XCTAssertTrue(loaded, "Expected ReviewView to render seeded reading groups; got: \(renderedTexts)")

        // Rubric cleaning: prefix stripped, space before punctuation removed, e.g. not split, ranges converted to en-dash
        XCTAssertTrue(
            renderedTexts.contains("Do the following statements agree with the information given in Reading Passage 1 (e.g. dates and names)?"),
            "Expected cleaned TFNG intro paragraph 1 in \(renderedTexts)"
        )
        XCTAssertTrue(
            renderedTexts.contains("Write your answers in boxes 1–2 (A–C, i–iv) on your answer sheet."),
            "Expected en-dash range conversion in \(renderedTexts)"
        )
        XCTAssertFalse(renderedTexts.contains(where: { $0.hasPrefix("Questions 1-2:") }))

        // TFNG legend parsing
        XCTAssertTrue(renderedTexts.contains("if the statement agrees with the information"))
        XCTAssertTrue(renderedTexts.contains("if the statement contradicts the information"))
        XCTAssertTrue(renderedTexts.contains("if there is no information on this"))

        // SharedOptionPoolView list title extraction with apostrophe
        XCTAssertTrue(renderedTexts.contains("List of researchers' names"))

        // Headings fallback rubric truncation before "List of Headings i"
        XCTAssertTrue(
            renderedTexts.contains("Choose the correct heading for Section A from the list of headings below."),
            "Expected headings fallback rubric in \(renderedTexts)"
        )
        XCTAssertFalse(renderedTexts.contains(where: { $0.contains("List of Headings i Early origins") }))

        // QuestionPromptClue numbered statement & trailing blank underscore stripping
        XCTAssertTrue(renderedTexts.contains("Ancient maps used café symbols and punctuation."))
        XCTAssertTrue(renderedTexts.contains("Study of naïve coastal currents"))
        XCTAssertFalse(renderedTexts.contains(where: { $0.contains("Study of naïve coastal currents ____") }))

        // Inline blank formatting (note completion + leading own blank snippet after rubricEndRegex)
        XCTAssertTrue(renderedTexts.contains(where: { $0.contains("Winter shelter uses 5\u{00A0}________ for warmth.") }))
        XCTAssertTrue(renderedTexts.contains(where: { $0.contains("6\u{00A0}________ protects the café roof.") }))
        XCTAssertFalse(renderedTexts.contains(where: { $0.contains("Write ONE WORD for each answer. 6") }))

        // DiagnosisFormatter answer echo stripping (leading + parenthetical) while preserving non-echo parenthetical
        XCTAssertTrue(
            renderedTexts.contains("原文明确指出现代海图保留了该标记（注意：并非未提及）。"),
            "Expected stripped diagnosis in \(renderedTexts)"
        )
        XCTAssertFalse(renderedTexts.contains(where: { $0.contains("答案：FALSE") }))
    }
}
