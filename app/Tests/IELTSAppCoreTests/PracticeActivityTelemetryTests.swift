import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSWeb

final class PracticeActivityTelemetryTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let uuid = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-practice-activity-tests-\(uuid)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        defaultsSuiteName = "io.github.nanzhi84.IELTSWorkbench.tests.\(uuid)"
    }

    override func tearDownWithError() throws {
        if let suite = defaultsSuiteName {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuiteName = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func makeControllerAndDB(name: String) throws -> (KoolearnWebController, DatabaseManager, ObservabilityRecorder, String) {
        let dbURL = tempDir.appendingPathComponent("\(name).db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db, sessionId: "test-session-\(name)")
        let defaults = UserDefaults(suiteName: defaultsSuiteName) ?? .standard
        let controller = KoolearnWebController(userDefaults: defaults)
        controller.observabilityRecorder = recorder
        return (controller, db, recorder, dbURL.path)
    }

    private struct RawAudioSpanRow {
        let logId: Int64
        let partIndex: Int
        let startSec: Double
        let endSec: Double
        let playbackRate: Double
        let trigger: String
        let skill: String
        let entityType: String
        let entityId: Int64
        let barSurface: String
        let trackKind: String
        let playSessionId: String
        let trackDurationSec: Double?
        let endReason: String
    }

    private func fetchAudioSpanRows(at dbPath: String) -> [RawAudioSpanRow] {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath)")
            return []
        }
        defer { sqlite3_close_v2(db) }

        let sql = """
        SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger,
               skill, entity_type, entity_id, bar_surface, track_kind,
               play_session_id, track_duration_sec, end_reason
        FROM obs_audio_play_spans
        ORDER BY id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            XCTFail("Failed to prepare obs_audio_play_spans query")
            return []
        }
        defer { sqlite3_finalize(stmt) }

        func colStr(_ idx: Int32) -> String {
            sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? ""
        }

        var rows: [RawAudioSpanRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let dur: Double? = sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 12)
            rows.append(RawAudioSpanRow(
                logId: sqlite3_column_int64(stmt, 0),
                partIndex: Int(sqlite3_column_int64(stmt, 1)),
                startSec: sqlite3_column_double(stmt, 2),
                endSec: sqlite3_column_double(stmt, 3),
                playbackRate: sqlite3_column_double(stmt, 4),
                trigger: colStr(5),
                skill: colStr(6),
                entityType: colStr(7),
                entityId: sqlite3_column_int64(stmt, 8),
                barSurface: colStr(9),
                trackKind: colStr(10),
                playSessionId: colStr(11),
                trackDurationSec: dur,
                endReason: colStr(13)
            ))
        }
        return rows
    }

    private func decodeMetaDict(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }

    private func makeEvent(
        tsMs: Int,
        kind: String,
        routeURL: String,
        skill: String,
        entityId: String = "",
        passageKey: String = "",
        isTrusted: Bool = true,
        target: [String: Any] = [:],
        payload: [String: Any] = [:]
    ) -> [String: Any] {
        var event: [String: Any] = [
            "ts_ms": tsMs,
            "kind": kind,
            "route_url": routeURL,
            "skill": skill,
            "is_trusted": isTrusted,
            "target": target,
            "payload": payload,
        ]
        if !entityId.isEmpty { event["entity_id"] = entityId }
        if !passageKey.isEmpty { event["passage_key"] = passageKey }
        return event
    }

    private func makeEnvelope(schemaVersion: Int = 1, events: [[String: Any]]) -> [String: Any] {
        [
            "schema_version": schemaVersion,
            "events": events,
        ]
    }

    func testIsAllowedScriptMessageGatesPracticeActivityChannel() {
        let channel = "ieltsWorkbenchPracticeActivity"
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "ielts.koolearn.com")
        ))
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com.")
        ))

        // Reject subframe, insecure http, auth-only hosts, and foreign domains.
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: false, scheme: "https", host: "liuxue.koolearn.com")
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "http", host: "liuxue.koolearn.com")
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "login.koolearn.com")
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "i.koolearn.com")
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "evil.example.com")
        ))

        // Sanity: auth-only host remains allowed for loginState but NOT for practiceActivity.
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(
            name: "ieltsWorkbenchLoginState",
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "login.koolearn.com")
        ))
    }

    func testIsAllowedPracticeActivityURLRejectsBlockedPathsRawAndPercentEncoded() {
        // Allowed practice routes, including query param `?source=order`.
        XCTAssertTrue(KoolearnWebController.isAllowedPracticeActivityURL(
            "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order"
        ))
        XCTAssertTrue(KoolearnWebController.isAllowedPracticeActivityURL(
            "https://ielts.koolearn.com/ielts/write/answer/?id=99&part=2&tab=task2"
        ))

        // Blocked raw paths, percent-encoded paths, insecure schemes, and non-practice hosts.
        let blockedURLs = [
            "https://liuxue.koolearn.com/login",
            "https://liuxue.koolearn.com/sso/callback",
            "https://liuxue.koolearn.com/signin",
            "https://liuxue.koolearn.com/auth/verify",
            "https://liuxue.koolearn.com/register",
            "https://liuxue.koolearn.com/logout",
            "https://liuxue.koolearn.com/account/security",
            "https://liuxue.koolearn.com/ielts/user/center",
            "https://liuxue.koolearn.com/pay/create",
            "https://liuxue.koolearn.com/vip/upgrade",
            "https://liuxue.koolearn.com/order/detail",
            "https://liuxue.koolearn.com/checkout",
            "https://liuxue.koolearn.com/%6c%6f%67%69%6e",
            "https://liuxue.koolearn.com/ielts/%75%73%65%72/profile",
            "https://ielts.koolearn.com/%70%61%79/step1",
            "https://ielts.koolearn.com/%41%55%54%48/callback",
            "http://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            "https://login.koolearn.com/ielts/read/answer/?id=4220",
            "https://i.koolearn.com/ielts/read/answer/?id=4220",
            "https://evil.example.com/ielts/read/answer/?id=4220",
            "",
        ]
        for url in blockedURLs {
            XCTAssertFalse(
                KoolearnWebController.isAllowedPracticeActivityURL(url),
                "Expected blocked activity URL to be rejected: \(url)"
            )
        }
    }

    @MainActor
    func testReceivePracticeActivityEnforcesSchemaVersionBatchCapOriginGateAndURLSanitization() async throws {
        let (controller, db, recorder, _) = try makeControllerAndDB(name: "security_caps")

        // 1) Wrong schema_version is ignored.
        controller.receivePracticeActivityMessage(makeEnvelope(
            schemaVersion: 2,
            events: [
                makeEvent(
                    tsMs: 1_796_700_123_456,
                    kind: "web_click",
                    routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                    skill: "reading",
                    target: ["tag": "button", "id": "bad_schema_btn"]
                ),
            ]
        ))
        _ = await recorder.flushNow()
        XCTAssertTrue(try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web").isEmpty)

        // 2) Untrusted origin via handleScriptMessage is rejected.
        let rejected = controller.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: makeEnvelope(events: [
                makeEvent(
                    tsMs: 1_796_700_123_456,
                    kind: "web_click",
                    routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                    skill: "reading",
                    target: ["tag": "button", "id": "from_login_host"]
                ),
            ]),
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "login.koolearn.com")
        )
        XCTAssertFalse(rejected)
        _ = await recorder.flushNow()
        XCTAssertTrue(try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web").isEmpty)

        // 3) Blocked paths are dropped while valid URLs have sensitive query params redacted and practice params preserved.
        controller.receivePracticeActivityMessage(makeEnvelope(events: [
            makeEvent(
                tsMs: 1_796_700_123_456,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/login?token=LEAK_1",
                skill: "reading",
                target: ["tag": "button", "id": "blocked_login"]
            ),
            makeEvent(
                tsMs: 1_796_700_123_457,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/%61%75%74%68/sso",
                skill: "reading",
                target: ["tag": "button", "id": "blocked_encoded"]
            ),
            makeEvent(
                tsMs: 1_796_700_123_458,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order&questionNo=2&token=SUPER_SECRET_TOKEN",
                skill: "reading",
                entityId: "4220",
                target: ["tag": "a", "id": "nav_q2"],
                payload: ["href": "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&ticket=SECRET_TICKET&tab=passage2"]
            ),
        ]))
        _ = await recorder.flushNow()
        let clickRows = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 50)
        XCTAssertEqual(clickRows.count, 1)
        let clickMeta = decodeMetaDict(clickRows[0].meta_json)
        let routeURL = clickMeta["route_url"] as? String ?? ""
        let href = clickMeta["href"] as? String ?? ""
        XCTAssertTrue(routeURL.contains("id=4220"))
        XCTAssertTrue(routeURL.contains("source=order"))
        XCTAssertTrue(routeURL.contains("questionNo=2"))
        XCTAssertFalse(routeURL.contains("SUPER_SECRET_TOKEN"))
        XCTAssertTrue(href.contains("tab=passage2"))
        XCTAssertFalse(href.contains("SECRET_TICKET"))

        // 4) Batch cap enforces at most 32 events per IPC envelope.
        let oversizedEvents: [[String: Any]] = (1...40).map { idx in
            makeEvent(
                tsMs: 1_796_700_200_000 + idx,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=7001",
                skill: "listening",
                entityId: "7001",
                target: ["tag": "button", "id": "btn_\(idx)"]
            )
        }
        controller.receivePracticeActivityMessage(makeEnvelope(events: oversizedEvents))
        _ = await recorder.flushNow()
        let listeningClicks = try db.fetchObservabilityEvents(
            eventType: "web_click", source: "koolearn_web", surface: "koolearn.listening", limit: 100
        )
        XCTAssertEqual(listeningClicks.count, 32)
    }

    @MainActor
    func testReceivePracticeActivityRoutesAllSevenKindsAndPreservesLearningContent() async throws {
        let (controller, db, recorder, dbPath) = try makeControllerAndDB(name: "all_seven_kinds")

        let longLabel = String(repeating: "L", count: 160)
        let longBlankInput = String(repeating: "B", count: 620)
        let richEssay = "In modern cities, citizens debate whether email like student@example.com or phrases such as password=metaphor should appear in academic essays. "
            + String(repeating: "Furthermore, public investment in clean transit strengthens regional resilience. ", count: 10)
        XCTAssertGreaterThan(richEssay.count, 700)
        let oversizedEssay = String(repeating: "E", count: 34_000)

        let events: [[String: Any]] = [
            // 1) web_click
            makeEvent(
                tsMs: 1_796_700_300_001,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order",
                skill: "reading",
                entityId: "4220",
                passageKey: "read:4220",
                target: [
                    "tag": "input",
                    "role": "",
                    "id": "titleNum9",
                    "q_num": 9,
                    "class_prefix": "style_gap-filing-title",
                    "label": longLabel,
                ],
                payload: ["input_type": "text"]
            ),
            // 2) web_route (valid next_url + blocked prev_url omitted)
            makeEvent(
                tsMs: 1_796_700_300_002,
                kind: "web_route",
                routeURL: "https://liuxue.koolearn.com/ielts/speak/answer/?id=5100&questionNo=3&token=DROP_ME",
                skill: "speaking",
                entityId: "5100",
                payload: [
                    "prev_url": "https://liuxue.koolearn.com/login?secret=NOPE",
                    "next_url": "https://liuxue.koolearn.com/ielts/speak/answer/?id=5100&questionNo=3&token=DROP_ME",
                    "trigger": "pushState",
                ]
            ),
            // 2b) web_route with blocked next_url -> dropped
            makeEvent(
                tsMs: 1_796_700_300_003,
                kind: "web_route",
                routeURL: "https://liuxue.koolearn.com/ielts/speak/answer/?id=5100",
                skill: "speaking",
                entityId: "5100",
                payload: [
                    "prev_url": "https://liuxue.koolearn.com/ielts/speak/answer/?id=5100",
                    "next_url": "https://liuxue.koolearn.com/pay/checkout",
                    "trigger": "pushState",
                ]
            ),
            // 3) web_input_commit (capped at 500 chars)
            makeEvent(
                tsMs: 1_796_700_300_004,
                kind: "web_input_commit",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                skill: "reading",
                entityId: "4220",
                target: ["tag": "input", "id": "titleNum9", "q_num": 9],
                payload: [
                    "field_key": "q9",
                    "value": longBlankInput,
                    "prev_value": "prior_answer",
                    "trigger": "blur",
                ]
            ),
            // 4) web_option_select
            makeEvent(
                tsMs: 1_796_700_300_005,
                kind: "web_option_select",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                skill: "reading",
                entityId: "4220",
                target: ["tag": "li", "q_num": 12],
                payload: [
                    "field_key": "q12",
                    "value": "TRUE",
                    "checked": true,
                    "trigger": "click",
                ]
            ),
            // 5a) web_draft_snapshot (> 512 chars + PII-like text preserved intact + JS content_hash preserved)
            makeEvent(
                tsMs: 1_796_700_300_006,
                kind: "web_draft_snapshot",
                routeURL: "https://liuxue.koolearn.com/ielts/write/answer/?id=8801",
                skill: "writing",
                entityId: "8801",
                target: ["tag": "textarea", "id": "essay_box"],
                payload: [
                    "task_type": "task2",
                    "word_count": 128,
                    "char_count": richEssay.count,
                    "char_delta": 64,
                    "content_hash": "js_hash_8801_v1",
                    "essay_text": richEssay,
                    "trigger": "idle_pause",
                ]
            ),
            // 5b) web_draft_snapshot (> 32,768 chars capped via capLearningContent)
            makeEvent(
                tsMs: 1_796_700_300_007,
                kind: "web_draft_snapshot",
                routeURL: "https://liuxue.koolearn.com/ielts/write/answer/?id=8802",
                skill: "writing",
                entityId: "8802",
                target: ["tag": "textarea", "id": "essay_box"],
                payload: [
                    "task_type": "task2",
                    "content_hash": "js_hash_8802_cap",
                    "essay_text": oversizedEssay,
                    "trigger": "blur",
                ]
            ),
            // 6a) web_submit formal writing submit
            makeEvent(
                tsMs: 1_796_700_300_008,
                kind: "web_submit",
                routeURL: "https://liuxue.koolearn.com/ielts/write/answer/?id=8801",
                skill: "writing",
                entityId: "8801",
                payload: [
                    "endpoint": "saveUserNote",
                    "method": "POST",
                    "http_status": 200,
                    "biz_status": 0,
                    "question_code": "W_8801",
                    "essay_text": "Final submitted IELTS Task 2 essay body.",
                    "duration_sec": 1842.5,
                    "is_formal": true,
                ]
            ),
            // 6b) web_submit non-formal draft autosave failure
            makeEvent(
                tsMs: 1_796_700_300_009,
                kind: "web_submit",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                payload: [
                    "endpoint": "submitSingleUserAnswer",
                    "method": "POST",
                    "http_status": 500,
                    "biz_status": "ERR_NET",
                    "question_code": "L_9901_Q4",
                    "submitted_answer": "museum",
                    "is_formal": false,
                ]
            ),
            // 7a) web_audio pause with valid span (end_sec > start_sec) -> obs_audio_events + obs_audio_play_spans
            makeEvent(
                tsMs: 1_796_700_300_010,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "pause",
                    "start_sec": 10.5,
                    "end_sec": 25.0,
                    "duration_sec": 120.0,
                    "playback_rate": 1.25,
                    "src_hash": "audio_src_1",
                ]
            ),
            // 7b) web_audio play with zero-length span -> obs_audio_events only (no span)
            makeEvent(
                tsMs: 1_796_700_300_011,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "play",
                    "start_sec": 25.0,
                    "end_sec": 25.0,
                    "duration_sec": 120.0,
                    "playback_rate": 1.0,
                    "src_hash": "audio_src_2",
                ]
            ),
            // 7c) web_audio ratechange + seeking + ended action mappings
            makeEvent(
                tsMs: 1_796_700_300_012,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "ratechange",
                    "playback_rate": 1.5,
                    "src_hash": "audio_src_1",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_300_013,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeking",
                    "start_sec": 25.0,
                    "end_sec": 12.0,
                    "src_hash": "audio_src_1",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_300_014,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "ended",
                    "start_sec": 100.0,
                    "end_sec": 120.0,
                    "duration_sec": 120.0,
                    "playback_rate": 1.0,
                    "src_hash": "audio_src_1",
                ]
            ),
        ]

        let handled = controller.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: makeEnvelope(events: events),
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")
        )
        XCTAssertTrue(handled)
        _ = await recorder.flushNow()

        // Verify web_click.
        let webClicks = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 20)
        XCTAssertEqual(webClicks.count, 1)
        XCTAssertEqual(webClicks[0].surface, "koolearn.reading")
        XCTAssertEqual(webClicks[0].control_id, "titleNum9")
        let clickMeta = decodeMetaDict(webClicks[0].meta_json)
        XCTAssertEqual((clickMeta["label"] as? String)?.count, 120)
        XCTAssertEqual(clickMeta["q_num"] as? String, "9")

        // Verify web_route (only the allowed next_url persisted; blocked prev_url omitted; token redacted).
        let webRoutes = try db.fetchObservabilityEvents(eventType: "web_route", source: "koolearn_web", limit: 20)
        XCTAssertEqual(webRoutes.count, 1)
        XCTAssertEqual(webRoutes[0].surface, "koolearn.speaking")
        XCTAssertEqual(webRoutes[0].control_id, "route_change")
        let routeMeta = decodeMetaDict(webRoutes[0].meta_json)
        let nextURL = routeMeta["next_url"] as? String ?? ""
        XCTAssertTrue(nextURL.contains("questionNo=3"))
        XCTAssertFalse(nextURL.contains("DROP_ME"))
        XCTAssertNil(routeMeta["prev_url"])

        // Verify web_input_commit (capped at 500).
        let commits = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_input_commit", limit: 20)
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].action, "commit")
        XCTAssertEqual(commits[0].content_text.count, 500)
        XCTAssertEqual(commits[0].previous_text, "prior_answer")
        XCTAssertEqual(commits[0].trigger, "blur")

        // Verify web_option_select.
        let options = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_option_select", limit: 20)
        XCTAssertEqual(options.count, 1)
        XCTAssertEqual(options[0].action, "select")
        XCTAssertEqual(options[0].content_text, "TRUE")
        XCTAssertEqual(decodeMetaDict(options[0].meta_json)["checked"] as? String, "true")

        // Verify web_draft_snapshot (raw learning text preserved without sanitizeText + 32,768 cap + JS content_hash preserved).
        let drafts = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_draft_snapshot", limit: 20)
        XCTAssertEqual(drafts.count, 2)
        let richDraft = try XCTUnwrap(drafts.first(where: { $0.entity_id == "8801" }))
        XCTAssertEqual(richDraft.content_hash, "js_hash_8801_v1")
        XCTAssertEqual(richDraft.content_text, richEssay)
        XCTAssertTrue(richDraft.content_text.contains("student@example.com"))
        XCTAssertTrue(richDraft.content_text.contains("password=metaphor"))

        let cappedDraft = try XCTUnwrap(drafts.first(where: { $0.entity_id == "8802" }))
        XCTAssertEqual(cappedDraft.content_hash, "js_hash_8802_cap")
        XCTAssertEqual(cappedDraft.content_text.count, ObsSanitizer.maxInputContentLength)

        // Verify web_submit dual-write to obs_ui_events + obs_input_events.
        let submitUI = try db.fetchObservabilityEvents(eventType: "web_submit", source: "koolearn_web", limit: 20)
        XCTAssertEqual(submitUI.count, 2)
        let submitInputs = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_submit", limit: 20)
        XCTAssertEqual(submitInputs.count, 2)
        let formalSubmit = try XCTUnwrap(submitInputs.first(where: { $0.entity_id == "8801" }))
        XCTAssertEqual(formalSubmit.action, "submit")
        XCTAssertEqual(formalSubmit.outcome, "http_200")
        XCTAssertEqual(formalSubmit.content_text, "Final submitted IELTS Task 2 essay body.")
        let draftSubmit = try XCTUnwrap(submitInputs.first(where: { $0.entity_id == "9901" }))
        XCTAssertEqual(draftSubmit.action, "draft_snapshot")
        XCTAssertEqual(draftSubmit.outcome, "http_err_500")
        XCTAssertEqual(draftSubmit.content_text, "museum")

        // Verify web_audio -> obs_audio_events + obs_audio_play_spans.
        let audioEvents = try db.fetchObservabilityAudioEvents(barSurface: "koolearn_web_audio", limit: 20)
        XCTAssertEqual(audioEvents.count, 5)
        XCTAssertEqual(
            Set(audioEvents.map(\.action)),
            Set(["pause", "play", "rate_change", "seek", "complete"])
        )
        let pauseEvent = try XCTUnwrap(audioEvents.first(where: { $0.action == "pause" }))
        XCTAssertEqual(pauseEvent.source, "koolearn_web")
        XCTAssertEqual(pauseEvent.skill, "listening")
        XCTAssertEqual(pauseEvent.entity_type, "koolearn_web")
        XCTAssertEqual(pauseEvent.entity_id, 9901)
        XCTAssertEqual(pauseEvent.play_session_id, "audio_src_1")
        XCTAssertEqual(pauseEvent.from_sec, 10.5)
        XCTAssertEqual(pauseEvent.to_sec, 25.0)
        XCTAssertEqual(pauseEvent.to_rate, 1.25)

        let spans = fetchAudioSpanRows(at: dbPath)
        XCTAssertEqual(spans.count, 2, "Only pause (10.5->25.0) and ended (100.0->120.0) should persist audio spans")
        XCTAssertEqual(spans[0].logId, 0)
        XCTAssertEqual(spans[0].partIndex, 0)
        XCTAssertEqual(spans[0].startSec, 10.5, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 25.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].playbackRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(spans[0].trigger, "web:pause")
        XCTAssertEqual(spans[0].skill, "listening")
        XCTAssertEqual(spans[0].entityType, "koolearn_web")
        XCTAssertEqual(spans[0].entityId, 9901)
        XCTAssertEqual(spans[0].barSurface, "koolearn_web_audio")
        XCTAssertEqual(spans[0].trackKind, "web_audio")
        XCTAssertEqual(spans[0].playSessionId, "audio_src_1")
        XCTAssertEqual(spans[0].endReason, "pause")

        XCTAssertEqual(spans[1].startSec, 100.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endSec, 120.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].trigger, "web:ended")
        XCTAssertEqual(spans[1].endReason, "ended")
    }

    @MainActor
    func testTraceIDValidationAndPropagationAcrossPracticeActivityAndAutoCapture() async throws {
        let (controller, db, recorder, _) = try makeControllerAndDB(name: "trace_propagation")
        let routeTraceId = "tr_0123456789abcdef"

        XCTAssertEqual(KoolearnWebController.validatedTraceID(from: routeTraceId), routeTraceId)
        XCTAssertEqual(KoolearnWebController.validatedTraceID(from: "TR_0123456789ABCDEF"), routeTraceId)
        XCTAssertNil(KoolearnWebController.validatedTraceID(from: "bad-trace"))
        XCTAssertNil(KoolearnWebController.validatedTraceID(from: "tr_12345"))
        XCTAssertNil(KoolearnWebController.validatedTraceID(from: "tr_0123456789abcdeg"))
        XCTAssertNil(KoolearnWebController.validatedTraceID(from: ""))
        XCTAssertNil(KoolearnWebController.validatedTraceID(from: nil))

        let fallbackResolved = KoolearnWebController.resolveTraceID(from: "malformed")
        XCTAssertNotNil(KoolearnWebController.validatedTraceID(from: fallbackResolved))

        var clickEvent = makeEvent(
            tsMs: 1_796_700_400_001,
            kind: "web_click",
            routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            skill: "reading",
            entityId: "4220",
            target: ["tag": "button", "id": "trace_btn"]
        )
        clickEvent["trace_id"] = routeTraceId

        var routeEvent = makeEvent(
            tsMs: 1_796_700_400_002,
            kind: "web_route",
            routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            skill: "reading",
            entityId: "4220",
            payload: ["next_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4220", "trigger": "pushState"]
        )
        routeEvent["trace_id"] = routeTraceId

        var inputEvent = makeEvent(
            tsMs: 1_796_700_400_003,
            kind: "web_input_commit",
            routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            skill: "reading",
            entityId: "4220",
            payload: ["field_key": "q1", "value": "bridge", "trigger": "blur"]
        )
        inputEvent["trace_id"] = routeTraceId

        var audioEvent = makeEvent(
            tsMs: 1_796_700_400_004,
            kind: "web_audio",
            routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=4220",
            skill: "listening",
            entityId: "4220",
            payload: ["action": "play", "start_sec": 0.0, "end_sec": 0.0, "src_hash": "aud_trace_1"]
        )
        audioEvent["trace_id"] = routeTraceId

        let legacyClickNoTrace = makeEvent(
            tsMs: 1_796_700_400_005,
            kind: "web_click",
            routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4221",
            skill: "reading",
            entityId: "4221",
            target: ["tag": "button", "id": "legacy_btn"]
        )

        controller.receivePracticeActivityMessage(makeEnvelope(events: [
            clickEvent, routeEvent, inputEvent, audioEvent, legacyClickNoTrace,
        ]))

        // Auto-capture with matching bridge_telemetry.trace_id links as child span under the same trace_id.
        let invalidJSONDict: [String: Any] = [
            "source_fingerprint": "fp_trace_link",
            "bridge_telemetry": ["trace_id": routeTraceId, "attempt_group_id": "ag_trace_1"],
            "payload": ["bad": Double.nan],
        ]
        controller.receiveAutoCaptureMessage(invalidJSONDict)

        // Auto-capture with malformed trace_id falls back to a freshly generated root trace_id.
        let badTraceAutoCapture: [String: Any] = [
            "source_fingerprint": "fp_bad_trace",
            "bridge_telemetry": ["trace_id": "not-a-valid-trace"],
            "payload": ["bad": Double.nan],
        ]
        controller.receiveAutoCaptureMessage(badTraceAutoCapture)

        _ = await recorder.flushNow()

        let tracedUIEvents = try db.fetchObservabilityEvents(traceID: routeTraceId, source: "koolearn_web", limit: 20)
        XCTAssertEqual(Set(tracedUIEvents.map(\.event_type)), Set(["web_click", "web_route"]))

        let allClicks = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 20)
        let legacyClick = try XCTUnwrap(allClicks.first(where: { $0.control_id == "legacy_btn" }))
        XCTAssertNotNil(KoolearnWebController.validatedTraceID(from: legacyClick.trace_id))
        XCTAssertNotEqual(legacyClick.trace_id, routeTraceId)

        let commits = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_input_commit", limit: 10)
        XCTAssertEqual(decodeMetaDict(commits.first?.meta_json)["trace_id"] as? String, routeTraceId)

        let audios = try db.fetchObservabilityAudioEvents(barSurface: "koolearn_web_audio", limit: 10)
        XCTAssertEqual(decodeMetaDict(audios.first?.meta_json)["trace_id"] as? String, routeTraceId)

        let autoCaptureSpans = recorder.recentSpans(limit: 20).filter { $0.name == "auto_capture" }
        let linkedSpan = try XCTUnwrap(autoCaptureSpans.first(where: { $0.trace_id == routeTraceId }))
        XCTAssertNotNil(linkedSpan.parent_span_id)
        XCTAssertFalse(linkedSpan.parent_span_id?.isEmpty ?? true)

        let fallbackSpan = try XCTUnwrap(autoCaptureSpans.first(where: { $0.trace_id != routeTraceId }))
        XCTAssertNotNil(KoolearnWebController.validatedTraceID(from: fallbackSpan.trace_id))
        XCTAssertNil(fallbackSpan.parent_span_id)
    }

    @MainActor
    func testBridgeErrorIngestionPersistsWebHealthAndRecentErrors() async throws {
        let (controller, db, recorder, _) = try makeControllerAndDB(name: "bridge_error_ingest")
        let routeTraceId = "tr_fedcba9876543210"

        var bridgeErrorEvent = makeEvent(
            tsMs: 1_796_700_500_001,
            kind: "bridge_error",
            routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            skill: "reading",
            entityId: "4220",
            isTrusted: false,
            payload: [
                "stage": "ipc_practice_activity",
                "error_name": "TypeError",
                "message": "postMessage failed token=SUPER_SECRET_123",
                "js_errors": 2,
                "total_js_errors": 4,
                "dropped_overflow": 3,
                "post_failures": 2,
                "requeued_chunks": 1,
                "dropped_retry_exhausted": 5,
            ]
        )
        bridgeErrorEvent["trace_id"] = routeTraceId

        controller.receivePracticeActivityMessage(makeEnvelope(events: [bridgeErrorEvent]))
        _ = await recorder.flushNow()

        let healthEvents = try db.fetchObservabilityEvents(eventType: "web_health", traceID: routeTraceId, limit: 20)
        let errRow = try XCTUnwrap(healthEvents.first(where: { $0.entity_type == "bridge_error" }))
        XCTAssertEqual(errRow.entity_id, "ipc_practice_activity")
        XCTAssertEqual(errRow.trace_id, routeTraceId)
        let meta = decodeMetaDict(errRow.meta_json)
        XCTAssertEqual(meta["stage"] as? String, "ipc_practice_activity")
        XCTAssertEqual(meta["dropped_overflow"] as? String, "3")
        XCTAssertEqual(meta["post_failures"] as? String, "2")
        XCTAssertEqual(meta["requeued_chunks"] as? String, "1")
        XCTAssertEqual(meta["dropped_retry_exhausted"] as? String, "5")
        XCTAssertFalse((errRow.meta_json ?? "").contains("SUPER_SECRET_123"))

        let recentErrors = recorder.recentErrorEvents(limit: 10)
        let recent = try XCTUnwrap(recentErrors.first(where: { $0.source == "web:bridge_error" }))
        XCTAssertEqual(recent.code, "bridge_error.ipc_practice_activity")
        XCTAssertFalse(recent.message.contains("SUPER_SECRET_123"))
    }

    @MainActor
    func testMalformedPayloadsAndBatchTruncationEmitWebHealthTelemetryAcrossChannels() async throws {
        let (controller, db, recorder, _) = try makeControllerAndDB(name: "discard_telemetry")
        let practiceOrigin = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")

        // 1) selection, quickSaveSelection, quickHighlight malformed payloads.
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchSelection", body: "not-a-dict", origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchSelection", body: ["selected_text": ""], origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchQuickSaveSelection", body: 12345, origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchQuickSaveSelection", body: ["selected_text": "   "], origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchQuickHighlight", body: "not-a-dict", origin: practiceOrigin))

        // 2) mediaDiscovered & loginState decode failures / missing urls.
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchMediaDiscovered", body: 999, origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchMediaDiscovered", body: ["urls": []], origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchLoginState", body: 999, origin: practiceOrigin))

        // 3) practiceActivity envelope errors + batch truncation + per-event discard paths.
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchPracticeActivity", body: 999, origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchPracticeActivity", body: makeEnvelope(schemaVersion: 2, events: []), origin: practiceOrigin))
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchPracticeActivity", body: makeEnvelope(events: []), origin: practiceOrigin))

        let oversized: [[String: Any]] = (1...35).map { idx in
            makeEvent(
                tsMs: 1_796_700_600_000 + idx,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                skill: "reading",
                target: ["tag": "button", "id": "b_\(idx)"]
            )
        }
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchPracticeActivity", body: makeEnvelope(events: oversized), origin: practiceOrigin))

        let perEventDiscards: [[String: Any]] = [
            makeEvent(tsMs: 1_796_700_601_001, kind: "", routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220", skill: "reading"),
            makeEvent(tsMs: 1_796_700_601_002, kind: "web_click", routeURL: "https://liuxue.koolearn.com/login", skill: "reading"),
            makeEvent(
                tsMs: 1_796_700_601_003, kind: "web_route",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220", skill: "reading",
                payload: ["next_url": "https://liuxue.koolearn.com/pay/checkout"]
            ),
            makeEvent(
                tsMs: 1_796_700_601_004, kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=4220", skill: "listening",
                payload: ["action": "unsupported_action"]
            ),
            makeEvent(
                tsMs: 1_796_700_601_005, kind: "mystery_event_kind",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220", skill: "reading"
            ),
        ]
        XCTAssertTrue(controller.handleScriptMessage(name: "ieltsWorkbenchPracticeActivity", body: makeEnvelope(events: perEventDiscards), origin: practiceOrigin))

        _ = await recorder.flushNow()

        let healthRows = try db.fetchObservabilityEvents(eventType: "web_health", limit: 100)
        let pairs: Set<String> = Set(healthRows.compactMap { row -> String? in
            guard row.entity_type == "bridge_ipc" else { return nil }
            let meta = decodeMetaDict(row.meta_json)
            guard let ch = meta["channel"] as? String, let reason = meta["drop_reason"] as? String else { return nil }
            return "\(ch)|\(reason)"
        })

        let expectedPairs: [String] = [
            "ieltsWorkbenchSelection|malformed_payload",
            "ieltsWorkbenchSelection|invalid_selection_draft",
            "ieltsWorkbenchQuickSaveSelection|malformed_payload",
            "ieltsWorkbenchQuickSaveSelection|invalid_selection_draft",
            "ieltsWorkbenchQuickHighlight|malformed_payload",
            "ieltsWorkbenchMediaDiscovered|decode_failed",
            "ieltsWorkbenchMediaDiscovered|missing_or_empty_urls",
            "ieltsWorkbenchLoginState|decode_failed",
            "ieltsWorkbenchPracticeActivity|decode_failed",
            "ieltsWorkbenchPracticeActivity|schema_version_mismatch",
            "ieltsWorkbenchPracticeActivity|invalid_or_empty_events",
            "ieltsWorkbenchPracticeActivity|batch_truncated",
            "ieltsWorkbenchPracticeActivity|missing_kind",
            "ieltsWorkbenchPracticeActivity|disallowed_url",
            "ieltsWorkbenchPracticeActivity|disallowed_next_url",
            "ieltsWorkbenchPracticeActivity|unmapped_audio_action",
            "ieltsWorkbenchPracticeActivity|unknown_kind",
        ]
        for expected in expectedPairs {
            XCTAssertTrue(pairs.contains(expected), "Missing web_health discard telemetry for \(expected); got \(pairs)")
        }
    }
}
