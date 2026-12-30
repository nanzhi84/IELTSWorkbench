import Foundation
import os
import XCTest
import IELTSData
import IELTSWeb

final class PracticeActivityTelemetryTests: XCTestCase {
    private var tempDir: URL!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-practice-activity-tests")
        testDefaults = makeIsolatedUserDefaults(prefix: "io.github.nanzhi84.IELTSWorkbench.tests")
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

    private func makeEnvelopeJSONString(schemaVersion: Int = 1, events: [[String: Any]]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: makeEnvelope(schemaVersion: schemaVersion, events: events))
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private final class MetricsCollector: Sendable {
        private let items = OSAllocatedUnfairLock<[KoolearnWebController.PracticeActivityWorkerThreadMetrics]>(initialState: [])

        func append(_ item: KoolearnWebController.PracticeActivityWorkerThreadMetrics) {
            items.withLock { $0.append(item) }
        }

        func snapshot() -> [KoolearnWebController.PracticeActivityWorkerThreadMetrics] {
            items.withLock { $0 }
        }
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
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "security_caps", userDefaults: testDefaults)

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
        await controller.drainPracticeActivityQueueForTesting()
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
        await controller.drainPracticeActivityQueueForTesting()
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
        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()
        let clickRows = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 50)
        XCTAssertEqual(clickRows.count, 1)
        let clickMeta = IELTSTestSupport.decodeMetaDict(clickRows[0].meta_json)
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
        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()
        let listeningClicks = try db.fetchObservabilityEvents(
            eventType: "web_click", source: "koolearn_web", surface: "koolearn.listening", limit: 100
        )
        XCTAssertEqual(listeningClicks.count, 32)
    }

    @MainActor
    func testReceivePracticeActivityRoutesAllSevenKindsAndPreservesLearningContent() async throws {
        let (controller, db, recorder, dbPath) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "all_seven_kinds", userDefaults: testDefaults)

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
            // 7c) web_audio ratechange + seeked + ended action mappings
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
                    "action": "seeked",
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
        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()

        // Verify web_click.
        let webClicks = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 20)
        XCTAssertEqual(webClicks.count, 1)
        XCTAssertEqual(webClicks[0].surface, "koolearn.reading")
        XCTAssertEqual(webClicks[0].control_id, "titleNum9")
        let clickMeta = IELTSTestSupport.decodeMetaDict(webClicks[0].meta_json)
        XCTAssertEqual((clickMeta["label"] as? String)?.count, 120)
        XCTAssertEqual(clickMeta["q_num"] as? String, "9")

        // Verify web_route (only the allowed next_url persisted; blocked prev_url omitted; token redacted).
        let webRoutes = try db.fetchObservabilityEvents(eventType: "web_route", source: "koolearn_web", limit: 20)
        XCTAssertEqual(webRoutes.count, 1)
        XCTAssertEqual(webRoutes[0].surface, "koolearn.speaking")
        XCTAssertEqual(webRoutes[0].control_id, "route_change")
        let routeMeta = IELTSTestSupport.decodeMetaDict(webRoutes[0].meta_json)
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
        XCTAssertEqual(IELTSTestSupport.decodeMetaDict(options[0].meta_json)["checked"] as? String, "true")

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

        let spans = IELTSTestSupport.fetchAudioSpanRows(at: dbPath)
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
    func testPracticeActivityWebAudioSeekScrubAndRateChangeTelemetry() async throws {
        let (controller, db, recorder, dbPath) = try IELTSTestSupport.makeControllerAndDB(
            in: tempDir, name: "web_audio_seek_ratechange", userDefaults: testDefaults
        )

        let route = "https://liuxue.koolearn.com/ielts/listen/answer/?id=9910"
        let events: [[String: Any]] = [
            // 1) Raw seeking events must be ignored (no obs_audio_events, no obs_audio_play_spans).
            makeEvent(
                tsMs: 1_796_700_350_001,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeking",
                    "start_sec": 0.0,
                    "end_sec": 30.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.0,
                    "src_hash": "seek_ignored",
                ]
            ),
            // 2) Forward seek while paused -> 1 .seek event, 0 spans.
            makeEvent(
                tsMs: 1_796_700_350_002,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeked",
                    "start_sec": 10.0,
                    "end_sec": 40.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.0,
                    "was_playing": false,
                    "src_hash": "seek_paused_fwd",
                ]
            ),
            // 3) Forward seek while playing (0->10 played, jump 10->40) -> 1 .seek + 1 played span (0->10).
            makeEvent(
                tsMs: 1_796_700_350_003,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeked",
                    "start_sec": 10.0,
                    "end_sec": 40.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.0,
                    "was_playing": true,
                    "span_start_sec": 0.0,
                    "span_end_sec": 10.0,
                    "span_rate": 1.0,
                    "src_hash": "seek_play_fwd",
                ]
            ),
            // 4) Backward seek while playing (10->25 played, jump 25->12) -> 1 .seek + 1 played span (10->25).
            makeEvent(
                tsMs: 1_796_700_350_004,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeked",
                    "start_sec": 25.0,
                    "end_sec": 12.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.25,
                    "was_playing": true,
                    "span_start_sec": 10.0,
                    "span_end_sec": 25.0,
                    "span_rate": 1.25,
                    "src_hash": "seek_play_bwd",
                ]
            ),
            // 5) Rapid seeking sequence followed by one seeked -> only 1 .seek row written.
            makeEvent(
                tsMs: 1_796_700_350_005,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeking",
                    "start_sec": 5.0,
                    "end_sec": 15.0,
                    "src_hash": "seek_rapid",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_350_006,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeking",
                    "start_sec": 5.0,
                    "end_sec": 35.0,
                    "src_hash": "seek_rapid",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_350_007,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeked",
                    "start_sec": 5.0,
                    "end_sec": 50.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.0,
                    "was_playing": true,
                    "span_start_sec": 0.0,
                    "span_end_sec": 5.0,
                    "span_rate": 1.0,
                    "src_hash": "seek_rapid",
                ]
            ),
            // 6) ratechange while playing -> prior span written with previous rate (1.0), not new rate (1.5).
            makeEvent(
                tsMs: 1_796_700_350_008,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "ratechange",
                    "start_sec": 0.0,
                    "end_sec": 12.5,
                    "duration_sec": 180.0,
                    "from_rate": 1.0,
                    "playback_rate": 1.5,
                    "was_playing": true,
                    "span_start_sec": 0.0,
                    "span_end_sec": 12.5,
                    "span_rate": 1.0,
                    "src_hash": "rate_playing",
                ]
            ),
            // 7) ratechange while paused -> event recorded, 0 spans written.
            makeEvent(
                tsMs: 1_796_700_350_009,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "ratechange",
                    "start_sec": 12.5,
                    "end_sec": 20.0,
                    "duration_sec": 180.0,
                    "from_rate": 1.5,
                    "playback_rate": 0.75,
                    "was_playing": false,
                    "src_hash": "rate_paused",
                ]
            ),
            // 8) Legacy seeked payload omitting was_playing and span_* -> 1 .seek event, 0 spans.
            makeEvent(
                tsMs: 1_796_700_350_010,
                kind: "web_audio",
                routeURL: route,
                skill: "listening",
                entityId: "9910",
                target: ["tag": "audio"],
                payload: [
                    "action": "seeked",
                    "start_sec": 15.0,
                    "end_sec": 45.0,
                    "duration_sec": 180.0,
                    "playback_rate": 1.0,
                    "src_hash": "seek_legacy",
                ]
            ),
        ]

        let handled = controller.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: makeEnvelope(events: events),
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")
        )
        XCTAssertTrue(handled)
        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()

        let audioEvents = try db.fetchObservabilityAudioEvents(barSurface: "koolearn_web_audio", limit: 30)
        // 3 seeking events ignored -> 7 persisted events (5 seek + 2 rate_change).
        XCTAssertEqual(audioEvents.count, 7)
        XCTAssertFalse(audioEvents.contains(where: { $0.play_session_id == "seek_ignored" }))
        XCTAssertEqual(audioEvents.filter { $0.action == "seek" }.count, 5)
        XCTAssertEqual(audioEvents.filter { $0.action == "rate_change" }.count, 2)

        let pausedFwd = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "seek_paused_fwd" }))
        XCTAssertEqual(pausedFwd.from_sec, 10.0)
        XCTAssertEqual(pausedFwd.to_sec, 40.0)
        XCTAssertEqual(pausedFwd.delta_sec, 30.0)
        XCTAssertEqual(pausedFwd.was_playing, false)
        XCTAssertEqual(pausedFwd.end_reason, "")

        let playFwd = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "seek_play_fwd" }))
        XCTAssertEqual(playFwd.from_sec, 10.0)
        XCTAssertEqual(playFwd.to_sec, 40.0)
        XCTAssertEqual(playFwd.delta_sec, 30.0)
        XCTAssertEqual(playFwd.was_playing, true)
        XCTAssertEqual(playFwd.end_reason, "seeked")

        let playBwd = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "seek_play_bwd" }))
        XCTAssertEqual(playBwd.from_sec, 25.0)
        XCTAssertEqual(playBwd.to_sec, 12.0)
        XCTAssertEqual(playBwd.delta_sec, -13.0)
        XCTAssertEqual(playBwd.was_playing, true)

        let rapid = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "seek_rapid" }))
        XCTAssertEqual(rapid.from_sec, 5.0)
        XCTAssertEqual(rapid.to_sec, 50.0)
        XCTAssertEqual(rapid.delta_sec, 45.0)

        let ratePlay = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "rate_playing" }))
        XCTAssertEqual(ratePlay.from_rate, 1.0)
        XCTAssertEqual(ratePlay.to_rate, 1.5)
        XCTAssertEqual(ratePlay.was_playing, true)
        XCTAssertEqual(ratePlay.end_reason, "ratechange")

        let ratePaused = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "rate_paused" }))
        XCTAssertEqual(ratePaused.from_rate, 1.5)
        XCTAssertEqual(ratePaused.to_rate, 0.75)
        XCTAssertEqual(ratePaused.was_playing, false)
        XCTAssertEqual(ratePaused.end_reason, "")

        let legacySeek = try XCTUnwrap(audioEvents.first(where: { $0.play_session_id == "seek_legacy" }))
        XCTAssertEqual(legacySeek.from_sec, 15.0)
        XCTAssertEqual(legacySeek.to_sec, 45.0)
        XCTAssertEqual(legacySeek.delta_sec, 30.0)
        XCTAssertNil(legacySeek.was_playing)

        // Verify spans: only the 3 playing seeks' pre-seek spans + 1 playing ratechange span = 4 rows.
        let spans = IELTSTestSupport.fetchAudioSpanRows(at: dbPath)
        XCTAssertEqual(spans.count, 4)

        XCTAssertEqual(spans[0].playSessionId, "seek_play_fwd")
        XCTAssertEqual(spans[0].startSec, 0.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 10.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].playbackRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].trigger, "web:seeked")

        XCTAssertEqual(spans[1].playSessionId, "seek_play_bwd")
        XCTAssertEqual(spans[1].startSec, 10.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endSec, 25.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].playbackRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(spans[1].trigger, "web:seeked")

        XCTAssertEqual(spans[2].playSessionId, "seek_rapid")
        XCTAssertEqual(spans[2].startSec, 0.0, accuracy: 0.001)
        XCTAssertEqual(spans[2].endSec, 5.0, accuracy: 0.001)
        XCTAssertEqual(spans[2].playbackRate, 1.0, accuracy: 0.001)

        XCTAssertEqual(spans[3].playSessionId, "rate_playing")
        XCTAssertEqual(spans[3].startSec, 0.0, accuracy: 0.001)
        XCTAssertEqual(spans[3].endSec, 12.5, accuracy: 0.001)
        XCTAssertEqual(spans[3].playbackRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(spans[3].trigger, "web:ratechange")
    }

    @MainActor
    func testPracticeActivityInputEventsFallbackToSHA256HashWhenContentHashAbsentOrBlank() async throws {
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(
            in: tempDir, name: "input_hash_fallback", userDefaults: testDefaults
        )

        let events: [[String: Any]] = [
            makeEvent(
                tsMs: 1_796_700_400_001,
                kind: "web_input_commit",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4301",
                skill: "reading",
                entityId: "4301",
                payload: [
                    "field_key": "q1",
                    "value": "absent_hash_value",
                    "trigger": "blur",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_400_002,
                kind: "web_option_select",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4301",
                skill: "reading",
                entityId: "4301",
                payload: [
                    "field_key": "q2",
                    "value": "NOT GIVEN",
                    "content_hash": "   \t\n  ",
                    "trigger": "click",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_400_003,
                kind: "web_draft_snapshot",
                routeURL: "https://liuxue.koolearn.com/ielts/write/answer/?id=8901",
                skill: "writing",
                entityId: "8901",
                payload: [
                    "essay_text": "Draft text without a JS hash.",
                    "content_hash": "   ",
                    "trigger": "idle_pause",
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_400_004,
                kind: "web_submit",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9905",
                skill: "listening",
                entityId: "9905",
                payload: [
                    "endpoint": "submitSingleUserAnswer",
                    "http_status": 200,
                    "submitted_answer": "library",
                    "is_formal": true,
                ]
            ),
            makeEvent(
                tsMs: 1_796_700_400_005,
                kind: "web_submit",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9906",
                skill: "listening",
                entityId: "9906",
                payload: [
                    "endpoint": "submitEmpty",
                    "http_status": 200,
                    "is_formal": true,
                ]
            ),
        ]

        let handled = controller.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: makeEnvelope(events: events),
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")
        )
        XCTAssertTrue(handled)
        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()

        let commits = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_input_commit", limit: 10)
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].content_hash, ObsSanitizer.sha256Hex("absent_hash_value"))

        let options = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_option_select", limit: 10)
        XCTAssertEqual(options.count, 1)
        XCTAssertEqual(options[0].content_hash, ObsSanitizer.sha256Hex("NOT GIVEN"))

        let drafts = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_draft_snapshot", limit: 10)
        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts[0].content_hash, ObsSanitizer.sha256Hex("Draft text without a JS hash."))

        let submitUI = try db.fetchObservabilityEvents(eventType: "web_submit", source: "koolearn_web", limit: 10)
        XCTAssertEqual(submitUI.count, 2)
        let submitInputs = try db.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_submit", limit: 10)
        XCTAssertEqual(submitInputs.count, 1)
        XCTAssertEqual(submitInputs[0].entity_id, "9905")
        XCTAssertEqual(submitInputs[0].content_hash, ObsSanitizer.sha256Hex("library"))
    }

    @MainActor
    func testPracticeActivityProcessesOffMainThreadWithStringAndDictionaryParity() async throws {
        let (stringController, stringDB, stringRecorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "parity_string", userDefaults: testDefaults)
        let (dictController, dictDB, dictRecorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "parity_dict", userDefaults: testDefaults)

        let stringMetrics = MetricsCollector()
        let dictMetrics = MetricsCollector()
        stringController.onPracticeActivityBatchProcessedForTesting = { stringMetrics.append($0) }
        dictController.onPracticeActivityBatchProcessedForTesting = { dictMetrics.append($0) }

        let events: [[String: Any]] = [
            makeEvent(
                tsMs: 1_796_700_400_001,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&token=SECRET_TOK",
                skill: "reading",
                entityId: "4220",
                passageKey: "read:4220",
                target: ["tag": "button", "id": "parity_btn", "q_num": 3, "label": "Next"]
            ),
            makeEvent(
                tsMs: 1_796_700_400_002,
                kind: "web_input_commit",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                skill: "reading",
                entityId: "4220",
                target: ["tag": "input", "id": "titleNum3", "q_num": 3],
                payload: ["field_key": "q3", "value": "glacier", "prev_value": "", "trigger": "blur"]
            ),
            makeEvent(
                tsMs: 1_796_700_400_003,
                kind: "web_audio",
                routeURL: "https://liuxue.koolearn.com/ielts/listen/answer/?id=9901",
                skill: "listening",
                entityId: "9901",
                target: ["tag": "audio"],
                payload: [
                    "action": "pause",
                    "start_sec": 5.0,
                    "end_sec": 15.0,
                    "duration_sec": 90.0,
                    "playback_rate": 1.0,
                    "src_hash": "parity_audio_1",
                ]
            ),
        ]

        let jsonBody = try makeEnvelopeJSONString(events: events)
        let dictBody = makeEnvelope(events: events)

        let stringHandled = stringController.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: jsonBody,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")
        )
        let dictHandled = dictController.handleScriptMessage(
            name: "ieltsWorkbenchPracticeActivity",
            body: dictBody,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com")
        )
        XCTAssertTrue(stringHandled)
        XCTAssertTrue(dictHandled)

        await stringController.drainPracticeActivityQueueForTesting()
        await dictController.drainPracticeActivityQueueForTesting()
        _ = await stringRecorder.flushNow()
        _ = await dictRecorder.flushNow()

        XCTAssertEqual(stringMetrics.snapshot(), [
            KoolearnWebController.PracticeActivityWorkerThreadMetrics(
                processedOffMainThread: true,
                recordedEventCount: 3
            ),
        ])
        XCTAssertEqual(dictMetrics.snapshot(), [
            KoolearnWebController.PracticeActivityWorkerThreadMetrics(
                processedOffMainThread: true,
                recordedEventCount: 3
            ),
        ])

        let stringClicks = try stringDB.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 20)
        let dictClicks = try dictDB.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 20)
        XCTAssertEqual(stringClicks.count, 1)
        XCTAssertEqual(dictClicks.count, 1)
        XCTAssertEqual(stringClicks[0].control_id, dictClicks[0].control_id)
        XCTAssertEqual(stringClicks[0].surface, dictClicks[0].surface)
        XCTAssertEqual(stringClicks[0].meta_json, dictClicks[0].meta_json)

        let stringInputs = try stringDB.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_input_commit", limit: 20)
        let dictInputs = try dictDB.fetchObservabilityInputEvents(source: "koolearn_web", fieldName: "web_input_commit", limit: 20)
        XCTAssertEqual(stringInputs.count, 1)
        XCTAssertEqual(dictInputs.count, 1)
        XCTAssertEqual(stringInputs[0].content_text, dictInputs[0].content_text)
        XCTAssertEqual(stringInputs[0].content_hash, dictInputs[0].content_hash)
        XCTAssertEqual(stringInputs[0].meta_json, dictInputs[0].meta_json)

        let stringAudio = try stringDB.fetchObservabilityAudioEvents(barSurface: "koolearn_web_audio", limit: 20)
        let dictAudio = try dictDB.fetchObservabilityAudioEvents(barSurface: "koolearn_web_audio", limit: 20)
        XCTAssertEqual(stringAudio.count, 1)
        XCTAssertEqual(dictAudio.count, 1)
        XCTAssertEqual(stringAudio[0].action, dictAudio[0].action)
        XCTAssertEqual(stringAudio[0].from_sec, dictAudio[0].from_sec)
        XCTAssertEqual(stringAudio[0].to_sec, dictAudio[0].to_sec)
    }

    @MainActor
    func testPracticeActivitySerialQueuePreservesOrderAcrossConsecutiveBatches() async throws {
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "serial_ordering", userDefaults: testDefaults)
        let metrics = MetricsCollector()
        controller.onPracticeActivityBatchProcessedForTesting = { metrics.append($0) }

        let batchCount = 4
        let eventsPerBatch = 5
        for batchIdx in 0..<batchCount {
            let batchEvents: [[String: Any]] = (0..<eventsPerBatch).map { offset in
                let seq = batchIdx * eventsPerBatch + offset + 1
                return makeEvent(
                    tsMs: 1_796_700_500_000 + seq,
                    kind: "web_click",
                    routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                    skill: "reading",
                    entityId: "4220",
                    target: ["tag": "button", "id": "seq_\(seq)"]
                )
            }
            if batchIdx % 2 == 0 {
                controller.receivePracticeActivityMessage(try makeEnvelopeJSONString(events: batchEvents))
            } else {
                controller.receivePracticeActivityMessage(makeEnvelope(events: batchEvents))
            }
        }

        await controller.drainPracticeActivityQueueForTesting()
        _ = await recorder.flushNow()

        let capturedMetrics = metrics.snapshot()
        XCTAssertEqual(capturedMetrics.count, batchCount)
        XCTAssertTrue(capturedMetrics.allSatisfy { $0.processedOffMainThread && $0.recordedEventCount == eventsPerBatch })

        let clicks = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 50)
        let orderedControlIDs = clicks.sorted { $0.id < $1.id }.map(\.control_id)
        let expectedControlIDs = (1...(batchCount * eventsPerBatch)).map { "seq_\($0)" }
        XCTAssertEqual(orderedControlIDs, expectedControlIDs)
    }

    @MainActor
    func testTearDownSynchronouslyDrainsPendingPracticeActivityBeforeTerminationFlush() throws {
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "teardown_drain", userDefaults: testDefaults)
        let batchEvents: [[String: Any]] = (1...12).map { idx in
            makeEvent(
                tsMs: 1_796_700_600_000 + idx,
                kind: "web_click",
                routeURL: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
                skill: "reading",
                entityId: "4220",
                target: ["tag": "button", "id": "teardown_\(idx)"]
            )
        }
        controller.receivePracticeActivityMessage(try makeEnvelopeJSONString(events: batchEvents))

        controller.tearDown()
        recorder.flushSynchronouslyForTermination()

        let clicks = try db.fetchObservabilityEvents(eventType: "web_click", source: "koolearn_web", limit: 50)
        XCTAssertEqual(clicks.count, 12)
        let orderedControlIDs = clicks.sorted { $0.id < $1.id }.map(\.control_id)
        XCTAssertEqual(orderedControlIDs, (1...12).map { "teardown_\($0)" })
    }

    func testFetchObservabilitySummaryNormalizesDrillSpansAndExcludesWebAndLegacySliceHeat() throws {
        let sessionId = "sess-obs-summary-listening-filter"
        let (db, dbURL, _) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "obs_summary_listening_filter",
            sessionId: sessionId
        )

        let blocksJSON = """
        [
            {"id":"p2-b1","label":"Opening","text":"Good morning everyone, welcome to the orientation.","start_sec":0.0,"end_sec":15.0},
            {"id":"p2-b4","label":"Target","text":"The marine research station opens at nine thirty.","start_sec":120.0,"end_sec":140.0}
        ]
        """
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path(percentEncoded: false),
            sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
            VALUES (101, '2026-12-26', 'listening', 'Cambridge 18 Test 1', 35, 8.0);
            INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
            VALUES (101, 2, 'Part 2', '\(blocksJSON.replacingOccurrences(of: "'", with: "''"))');
            """
        )

        let ts = "2026-12-26T12:00:00.000Z"
        _ = try db.insertObservabilityBatch(ObsBatch(audioSpans: [
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 101, partIndex: 2,
                startSec: 125.0, endSec: 135.0, playbackRate: 1.0, trigger: "play_button",
                skill: "listening", entityType: "practice_log", entityId: 101,
                barSurface: "listening_review_bar", trackKind: "listening_part",
                coordSpace: ObsAudioPlaySpanDraft.coordSpaceAbsolute
            ),
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 101, partIndex: 2,
                startSec: 122.0, endSec: 138.0, playbackRate: 1.0, trigger: "replay",
                skill: "listening", entityType: "review_drill", entityId: 501,
                reviewDrillId: 501, barSurface: "listening_cloze_bar", trackKind: "listening_slice",
                coordSpace: ObsAudioPlaySpanDraft.coordSpaceAbsolute
            ),
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 101, partIndex: 2,
                startSec: 2.0, endSec: 10.0, playbackRate: 1.0, trigger: "play_button",
                skill: "listening", entityType: "review_drill", entityId: 502,
                reviewDrillId: 502, barSurface: "listening_cloze_bar", trackKind: "listening_slice",
                coordSpace: ObsAudioPlaySpanDraft.coordSpaceSliceRelative
            ),
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 0, partIndex: 0,
                startSec: 5.0, endSec: 25.0, playbackRate: 1.25, trigger: "web:pause",
                skill: "listening", entityType: "koolearn_web", entityId: 9901,
                barSurface: "koolearn_web_audio", trackKind: "web_audio",
                coordSpace: ObsAudioPlaySpanDraft.coordSpaceAbsolute
            ),
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 0, partIndex: 1,
                startSec: 1.0, endSec: 9.0, playbackRate: 1.0, trigger: "play_button",
                skill: "listening", entityType: "practice_log", entityId: 0,
                barSurface: "listening_review_bar", trackKind: "listening_part"
            ),
            ObsAudioPlaySpanDraft(
                sessionId: sessionId, ts: ts, logId: 101, partIndex: 0,
                startSec: 1.0, endSec: 9.0, playbackRate: 1.0, trigger: "play_button",
                skill: "listening", entityType: "practice_log", entityId: 101,
                barSurface: "listening_review_bar", trackKind: "listening_part"
            ),
        ]))

        let summary = try db.fetchObservabilitySummary(sessionID: sessionId)
        XCTAssertEqual(summary.audio_play_spans.total_spans, 3)
        XCTAssertEqual(summary.audio_play_spans.total_played_sec, 34.0, accuracy: 0.001)
        XCTAssertEqual(summary.audio_play_spans.per_log_part.count, 1)

        let partStat = try XCTUnwrap(summary.audio_play_spans.per_log_part.first)
        XCTAssertEqual(partStat.log_id, 101)
        XCTAssertEqual(partStat.part_index, 2)
        XCTAssertEqual(partStat.span_count, 3)
        XCTAssertEqual(partStat.total_played_sec, 34.0, accuracy: 0.001)

        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat.count, 1)
        let heat = try XCTUnwrap(summary.audio_play_spans.transcript_block_heat.first)
        XCTAssertEqual(heat.log_id, 101)
        XCTAssertEqual(heat.part_index, 2)
        XCTAssertEqual(heat.block_id, "p2-b4")
        XCTAssertEqual(heat.hit_count, 2, "Only listening_part and normalized absolute listening_slice should hit p2-b4")
        XCTAssertEqual(heat.total_overlap_sec, 26.0, accuracy: 0.001)
        XCTAssertFalse(
            summary.audio_play_spans.transcript_block_heat.contains(where: { $0.block_id == "p2-b1" }),
            "Legacy slice_relative drill spans must not produce false hits on 0:00 opening blocks"
        )
    }

    func testV14ToV15UpgradeCreatesPreMigrationBackupAndTagsLegacySliceRowsIdempotently() throws {
        let dbDir = tempDir.appending(component: "v14_to_v15_upgrade", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = dbDir.appending(component: "ielts.db", directoryHint: .notDirectory)
        do {
            let initial = try DatabaseManager(path: dbURL.path(percentEncoded: false))
            initial.close()
        }

        let blocksJSON = """
        [
            {"id":"p1-b1","label":"Opening","text":"Opening transcript block.","start_sec":0.0,"end_sec":15.0},
            {"id":"p1-b3","label":"Drilled","text":"Drilled transcript block.","start_sec":90.0,"end_sec":110.0}
        ]
        """
        // Construct a real v1400 DB (user_version=1400, schema_version='14.0', NO coord_space column).
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path(percentEncoded: false),
            sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
            VALUES (201, '2026-12-25', 'listening', 'Cambridge 17 Test 2', 32, 7.5);
            INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
            VALUES (201, 1, 'Part 1', '\(blocksJSON.replacingOccurrences(of: "'", with: "''"))');
            ALTER TABLE obs_audio_play_spans DROP COLUMN coord_space;
            INSERT INTO obs_audio_play_spans (
                session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                skill, entity_type, entity_id, bar_surface, track_kind
            ) VALUES
                ('sess-upgrade', '2026-12-25T10:00:00.000Z', 201, 1, 0.0, 12.0, 1.0, 'play_button', 'listening', 'review_drill', 701, 'listening_cloze_bar', 'listening_slice'),
                ('sess-upgrade', '2026-12-25T10:01:00.000Z', 201, 1, 95.0, 105.0, 1.0, 'play_button', 'listening', 'practice_log', 201, 'listening_main_bar', 'listening_part'),
                ('sess-upgrade', '2026-12-25T10:02:00.000Z', 0, 0, 2.0, 14.0, 1.0, 'web:pause', 'listening', 'koolearn_web', 9901, 'koolearn_web_audio', 'web_audio');
            UPDATE settings SET value = '14.0' WHERE key = 'schema_version';
            PRAGMA user_version = 1400;
            """
        )

        // Re-opening upgrades the v1400 DB to v1500, creating a pre-v1500 backup BEFORE adding coord_space.
        do {
            let upgradedDB = try DatabaseManager(path: dbURL.path(percentEncoded: false))
            defer { upgradedDB.close() }

            let health = try upgradedDB.fetchDatabaseHealth()
            XCTAssertEqual(health.user_version, 1500)
            XCTAssertEqual(health.schema_version, "15.0")

            _ = try upgradedDB.insertObservabilityBatch(ObsBatch(audioSpans: [
                ObsAudioPlaySpanDraft(
                    sessionId: "sess-upgrade", ts: "2026-12-25T10:05:00.000Z", logId: 201, partIndex: 1,
                    startSec: 92.0, endSec: 108.0, playbackRate: 1.0, trigger: "replay",
                    skill: "listening", entityType: "review_drill", entityId: 702,
                    reviewDrillId: 702, barSurface: "listening_cloze_bar", trackKind: "listening_slice",
                    coordSpace: ObsAudioPlaySpanDraft.coordSpaceAbsolute
                ),
            ]))
        }

        // Verify pre-v1500 backup snapshot was captured with the pre-migration v1400 schema!
        let backupsDir = dbDir.appending(component: "backups", directoryHint: .isDirectory)
        let backupFiles = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
        let preV15Backups = backupFiles.filter {
            $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db"
        }
        XCTAssertEqual(preV15Backups.count, 1, "Expected 1 pre-v1500 backup snapshot before v1400->v1500 migration")
        let backupVerify = try DatabaseManager.verifyBackupSnapshot(at: preV15Backups[0].path(percentEncoded: false))
        XCTAssertTrue(backupVerify.ok, "Pre-v1500 backup verification failed: \(backupVerify.errors)")
        XCTAssertEqual(backupVerify.user_version, 1400)
        XCTAssertEqual(backupVerify.schema_version, "14.0")

        // Opening a second time verifies migration idempotency preserves the normalized row's absolute tag
        // and creates no extra pre-v1500 backup.
        let reopenedDB = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { reopenedDB.close() }
        let backupFilesAfterReopen = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db" }
        XCTAssertEqual(backupFilesAfterReopen.count, 1)

        let coordSpaces = IELTSTestSupport.querySQL(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT entity_id, track_kind, coord_space FROM obs_audio_play_spans ORDER BY id ASC;"
        ) { row in
            "\(row.int64(0))|\(row.string(1))|\(row.string(2))"
        }
        XCTAssertEqual(coordSpaces, [
            "701|listening_slice|slice_relative",
            "201|listening_part|absolute",
            "9901|web_audio|absolute",
            "702|listening_slice|absolute",
        ])

        let summary = try reopenedDB.fetchObservabilitySummary(sessionID: "sess-upgrade")
        XCTAssertEqual(summary.audio_play_spans.total_spans, 3)
        XCTAssertEqual(summary.audio_play_spans.total_played_sec, 38.0, accuracy: 0.001)
        XCTAssertEqual(summary.audio_play_spans.per_log_part.count, 1)
        XCTAssertEqual(summary.audio_play_spans.per_log_part[0].log_id, 201)
        XCTAssertEqual(summary.audio_play_spans.per_log_part[0].part_index, 1)

        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat.count, 1)
        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat[0].block_id, "p1-b3")
        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat[0].hit_count, 2)
        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat[0].total_overlap_sec, 26.0, accuracy: 0.001)
    }

    func testReadOnlySummaryOnUnmigratedV1400DatabaseSucceedsWithoutCoordSpaceColumn() throws {
        let dbURL = tempDir.appending(component: "readonly_v1400_no_coord_space.db", directoryHint: .notDirectory)
        do {
            let initial = try DatabaseManager(path: dbURL.path(percentEncoded: false))
            initial.close()
        }

        let blocksJSON = """
        [
            {"id":"p3-b1","label":"Opening","text":"Opening transcript block at zero.","start_sec":0.0,"end_sec":15.0},
            {"id":"p3-b5","label":"Middle","text":"Target discussion block.","start_sec":110.0,"end_sec":130.0}
        ]
        """
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path(percentEncoded: false),
            sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
            VALUES (301, '2026-12-24', 'listening', 'Cambridge 18 Test 3', 34, 7.5);
            INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
            VALUES (301, 3, 'Part 3', '\(blocksJSON.replacingOccurrences(of: "'", with: "''"))');
            ALTER TABLE obs_audio_play_spans DROP COLUMN coord_space;
            INSERT INTO obs_audio_play_spans (
                session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                skill, entity_type, entity_id, bar_surface, track_kind
            ) VALUES
                ('sess-ro-v14', '2026-12-24T10:00:00.000Z', 301, 3, 1.0, 11.0, 1.0, 'play_button', 'listening', 'review_drill', 801, 'listening_cloze_bar', 'listening_slice'),
                ('sess-ro-v14', '2026-12-24T10:01:00.000Z', 301, 3, 115.0, 125.0, 1.25, 'play_button', 'listening', 'practice_log', 301, 'listening_main_bar', 'listening_part'),
                ('sess-ro-v14', '2026-12-24T10:02:00.000Z', 0, 0, 2.0, 22.0, 1.0, 'web:pause', 'listening', 'koolearn_web', 9902, 'koolearn_web_audio', 'web_audio');
            UPDATE settings SET value = '14.0' WHERE key = 'schema_version';
            PRAGMA user_version = 1400;
            """
        )

        // Open strictly read-only against the un-migrated v1400 DB (no coord_space column).
        let readOnlyDB = try DatabaseManager(path: dbURL.path(percentEncoded: false), readOnly: true)
        defer { readOnlyDB.close() }

        let summary = try readOnlyDB.fetchObservabilitySummary(sessionID: "sess-ro-v14")
        XCTAssertEqual(summary.audio_play_spans.total_spans, 2)
        XCTAssertEqual(summary.audio_play_spans.total_played_sec, 20.0, accuracy: 0.001)
        XCTAssertEqual(summary.audio_play_spans.per_log_part.count, 1)
        XCTAssertEqual(summary.audio_play_spans.per_log_part[0].log_id, 301)
        XCTAssertEqual(summary.audio_play_spans.per_log_part[0].part_index, 3)
        XCTAssertEqual(summary.audio_play_spans.per_log_part[0].span_count, 2)

        // Legacy listening_slice row must be excluded from transcript_block_heat (no false hit on p3-b1),
        // while listening_part row still hits p3-b5 cleanly.
        XCTAssertEqual(summary.audio_play_spans.transcript_block_heat.count, 1)
        let heat = try XCTUnwrap(summary.audio_play_spans.transcript_block_heat.first)
        XCTAssertEqual(heat.block_id, "p3-b5")
        XCTAssertEqual(heat.hit_count, 1)
        XCTAssertEqual(heat.total_overlap_sec, 10.0, accuracy: 0.001)

        // Confirm the read-only open left user_version at 1400 and did NOT add coord_space.
        let columnsAfter = IELTSTestSupport.querySQL(at: dbURL.path(percentEncoded: false), sql: "PRAGMA table_info(obs_audio_play_spans);") { $0.string(1) }
        XCTAssertFalse(columnsAfter.contains("coord_space"))
        let uvAfter = IELTSTestSupport.querySQL(at: dbURL.path(percentEncoded: false), sql: "PRAGMA user_version;") { $0.int64(0) }.first
        XCTAssertEqual(uvAfter, 1400)
    }
}
