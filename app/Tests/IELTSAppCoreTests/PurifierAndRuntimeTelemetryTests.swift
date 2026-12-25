import Foundation
import XCTest
import IELTSData
import IELTSWeb

final class PurifierAndRuntimeTelemetryTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let uuid = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-purifier-runtime-telemetry-tests-\(uuid)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        defaultsSuiteName = "io.github.nanzhi84.IELTSWorkbench.tests.purifier.\(uuid)"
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
    private func makeControllerAndDB(name: String) throws -> (KoolearnWebController, DatabaseManager, ObservabilityRecorder) {
        let dbURL = tempDir.appendingPathComponent("\(name).db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db, sessionId: "test-session-\(name)")
        let defaults = UserDefaults(suiteName: defaultsSuiteName) ?? .standard
        let controller = KoolearnWebController(userDefaults: defaults)
        controller.observabilityRecorder = recorder
        return (controller, db, recorder)
    }

    private func decodeMetaDict(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }

    @MainActor
    func testRecordWebRuntimeTelemetryMapsPurifierCountersWithoutRecentErrorsOnCleanPayload() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "clean_counters")
        let url = URL(string: "https://liuxue.koolearn.com/ielts/write/result/?id=101")!
        let payload: [String: Any] = [
            "purifier": [
                "totalRuns": 8,
                "fullScans": 2,
                "incrementalScans": 6,
                "observerCallbacks": 24,
                "totalRunMs": 14.75,
                "pausedSwipersCount": 1,
                "clutterMarked": 15,
                "aiCorrectMarked": 4,
                "modalsHidden": 2,
                "tabsAutoSwitched": 1,
                "errors": 0,
                "lastError": "",
            ],
            "cache_before": ["ringCount": 10, "pinnedEntryCount": 2, "totalApproxBytes": 2048],
            "cache_after": ["ringCount": 3, "pinnedEntryCount": 2, "totalApproxBytes": 512],
            "dom_observer": ["bodySubtreeSubscribers": 2, "bodyPortalSubscribers": 1, "containerTargets": 3],
        ]

        controller.recordWebRuntimeTelemetry(trigger: "surface_leave", rawResult: payload, error: nil, url: url)
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].entity_type, "js_runtime")
        XCTAssertEqual(events[0].entity_id, "surface_leave")

        let meta = decodeMetaDict(events[0].meta_json)
        XCTAssertEqual(meta["purifier_runs"] as? String, "8")
        XCTAssertEqual(meta["purifier_clutter_marked"] as? String, "15")
        XCTAssertEqual(meta["purifier_ai_correct_marked"] as? String, "4")
        XCTAssertEqual(meta["purifier_modals_hidden"] as? String, "2")
        XCTAssertEqual(meta["purifier_tabs_auto_switched"] as? String, "1")
        XCTAssertEqual(meta["purifier_errors"] as? String, "0")
        XCTAssertNil(meta["prune_errors"])
        XCTAssertNil(meta["parse_error"])
        XCTAssertTrue(recorder.recentErrorEvents().isEmpty)
    }

    @MainActor
    func testRecordWebRuntimeTelemetryRecordsParseErrorAndRecentErrorForEmptyAndInvalidPayloads() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "parse_errors")
        let url = URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/")!

        controller.recordWebRuntimeTelemetry(trigger: "surface_leave", rawResult: nil, error: nil, url: url)
        controller.recordWebRuntimeTelemetry(trigger: "surface_leave", rawResult: "   ", error: nil, url: url)
        controller.recordWebRuntimeTelemetry(trigger: "memory_pressure", rawResult: "{bad-json", error: nil, url: url)
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
        XCTAssertEqual(events.count, 3)

        let parseErrors = events.compactMap { decodeMetaDict($0.meta_json)["parse_error"] as? String }
        XCTAssertEqual(parseErrors.filter { $0 == "empty_result" }.count, 2)
        XCTAssertEqual(parseErrors.filter { $0 == "invalid_json" }.count, 1)

        let recentErrors = recorder.recentErrorEvents(limit: 10)
        XCTAssertEqual(recentErrors.count, 3)
        XCTAssertTrue(recentErrors.allSatisfy { $0.source == "web:js_runtime" && $0.code == "parse_error" })
        XCTAssertTrue(recentErrors.contains { $0.message.contains("invalid_json") })
        XCTAssertTrue(recentErrors.contains { $0.message.contains("empty_result") })
    }

    @MainActor
    func testRecordWebRuntimeTelemetrySurfacesRecentErrorsForEvalPruneAndPurifierErrors() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "runtime_errors")
        let url = URL(string: "https://liuxue.koolearn.com/ielts/newmock/result/?testResultId=77")!

        let evalErr = NSError(
            domain: "WKErrorDomain",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "JS eval failed token=SECRET_EVAL_TOKEN"]
        )
        controller.recordWebRuntimeTelemetry(
            trigger: "surface_leave_mock_preserved", rawResult: nil, error: evalErr, url: url
        )

        let pruneErrPayload: [String: Any] = [
            "prune_errors": ["bridge:bridge boom token=SECRET_BRIDGE_TOK", "dom_observer:observer boom"],
            "purifier": ["totalRuns": 1, "errors": 0],
        ]
        controller.recordWebRuntimeTelemetry(
            trigger: "surface_leave_mock_preserved", rawResult: pruneErrPayload, error: nil, url: url
        )

        let purifierErrPayload: [String: Any] = [
            "purifier": [
                "totalRuns": 3,
                "errors": 2,
                "lastError": "collect_matches:corrupt_selector_boom",
            ],
        ]
        controller.recordWebRuntimeTelemetry(
            trigger: "memory_pressure", rawResult: purifierErrPayload, error: nil, url: url
        )
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
        XCTAssertEqual(events.count, 3)

        let metas = events.map { decodeMetaDict($0.meta_json) }
        let evalMeta = try XCTUnwrap(metas.first { $0["eval_error"] != nil })
        XCTAssertEqual(evalMeta["trigger"] as? String, "surface_leave_mock_preserved")
        XCTAssertFalse((evalMeta["eval_error"] as? String ?? "").contains("SECRET_EVAL_TOKEN"))

        let pruneMeta = try XCTUnwrap(metas.first { $0["prune_errors"] != nil })
        let pruneErrorsText = try XCTUnwrap(pruneMeta["prune_errors"] as? String)
        XCTAssertTrue(pruneErrorsText.contains("bridge:bridge boom"))
        XCTAssertTrue(pruneErrorsText.contains("dom_observer:observer boom"))
        XCTAssertFalse(pruneErrorsText.contains("SECRET_BRIDGE_TOK"))

        let purifierMeta = try XCTUnwrap(metas.first { $0["purifier_last_error"] != nil })
        XCTAssertEqual(purifierMeta["purifier_errors"] as? String, "2")
        XCTAssertEqual(purifierMeta["purifier_last_error"] as? String, "collect_matches:corrupt_selector_boom")

        let recentErrors = recorder.recentErrorEvents(limit: 10)
        XCTAssertEqual(recentErrors.count, 3)
        XCTAssertEqual(Set(recentErrors.compactMap(\.code)), Set(["eval_error", "prune_errors", "purifier_errors"]))
        XCTAssertTrue(recentErrors.allSatisfy { $0.source == "web:js_runtime" })
    }

    @MainActor
    func testSurfaceLeaveTelemetryTriggerAttributionForMockAndRegularRoutes() {
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/newmock/result/?id=1")
            ),
            "surface_leave_mock_preserved"
        )
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/mock/paper/2")
            ),
            "surface_leave_mock_preserved"
        )
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/analysis/read/3")
            ),
            "surface_leave_mock_preserved"
        )
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/speak/4?type=part23")
            ),
            "surface_leave_mock_preserved"
        )
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/"),
                hasActiveAutoCaptureParseTasks: true
            ),
            "surface_leave_mock_preserved"
        )
        XCTAssertEqual(
            KoolearnWebController.surfaceLeaveTelemetryTrigger(
                for: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/"),
                hasActiveAutoCaptureParseTasks: false
            ),
            "surface_leave"
        )
    }

    @MainActor
    func testHandlePureModeScriptErrorRecordsWebHealthEventAndRecentError() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "pure_mode_error")
        let url = URL(string: "https://liuxue.koolearn.com/ielts/practice/read/")!
        let err = NSError(
            domain: "WKErrorDomain",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: "togglePureModeJS threw token=SECRET_PURE_TOK"]
        )

        controller.handlePureModeScriptError(err, source: "syncPureMode", enabled: true, url: url)
        controller.handlePureModeScriptError(err, source: "applyPureMode", enabled: false, url: url)
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.entity_type == "pure_mode" })
        XCTAssertEqual(Set(events.compactMap(\.entity_id)), Set(["syncPureMode_failed", "applyPureMode_failed"]))
        for event in events {
            let meta = decodeMetaDict(event.meta_json)
            XCTAssertEqual(meta["event"] as? String, "pure_mode_script_failed")
            let detail = try XCTUnwrap(meta["error_detail"] as? String)
            XCTAssertFalse(detail.contains("SECRET_PURE_TOK"))
        }

        let recentErrors = recorder.recentErrorEvents(limit: 10)
        XCTAssertEqual(recentErrors.count, 2)
        XCTAssertTrue(recentErrors.allSatisfy { $0.source == "web:pure_mode" })
        XCTAssertEqual(Set(recentErrors.compactMap(\.code)), Set(["syncPureMode_failed", "applyPureMode_failed"]))
    }

    func testFocusCSSContainsNoHasSelectors() {
        XCTAssertFalse(KoolearnPurifier.focusCSS.contains(":has("))
    }
}
