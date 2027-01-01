import Foundation
import WebKit
import XCTest
import IELTSData
import IELTSWeb

final class PurifierAndRuntimeTelemetryTests: XCTestCase {
    private var tempDir: URL!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-purifier-runtime-telemetry-tests")
        testDefaults = makeIsolatedUserDefaults(prefix: "io.github.nanzhi84.IELTSWorkbench.tests.purifier")
    }

    @MainActor
    func testRecordWebRuntimeTelemetryMapsPurifierCountersWithoutRecentErrorsOnCleanPayload() async throws {
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "clean_counters", userDefaults: testDefaults)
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

        let meta = IELTSTestSupport.decodeMetaDict(events[0].meta_json)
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
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "parse_errors", userDefaults: testDefaults)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/")!

        controller.recordWebRuntimeTelemetry(trigger: "surface_leave", rawResult: nil, error: nil, url: url)
        controller.recordWebRuntimeTelemetry(trigger: "surface_leave", rawResult: "   ", error: nil, url: url)
        controller.recordWebRuntimeTelemetry(trigger: "memory_pressure", rawResult: "{bad-json", error: nil, url: url)
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
        XCTAssertEqual(events.count, 3)

        let parseErrors = events.compactMap { IELTSTestSupport.decodeMetaDict($0.meta_json)["parse_error"] as? String }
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
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "runtime_errors", userDefaults: testDefaults)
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

        let metas = events.map { IELTSTestSupport.decodeMetaDict($0.meta_json) }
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
        let (controller, db, recorder, _) = try IELTSTestSupport.makeControllerAndDB(in: tempDir, name: "pure_mode_error", userDefaults: testDefaults)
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
            let meta = IELTSTestSupport.decodeMetaDict(event.meta_json)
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

    @MainActor
    func testFocusCSSKeepsListeningLyricMaskOpaqueInActiveAndPausedStates() async throws {
        final class FinishNavigationDelegate: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Error>?

            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }

            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                continuation?.resume(throwing: error)
                continuation = nil
            }

            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                continuation?.resume(throwing: error)
                continuation = nil
            }
        }

        func parsedAlpha(from cssColor: String) -> Double? {
            let trimmed = cssColor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "transparent" { return 0.0 }
            if trimmed.hasPrefix("rgb("), trimmed.hasSuffix(")") {
                return 1.0
            }
            if trimmed.hasPrefix("rgba("), trimmed.hasSuffix(")") {
                let body = trimmed.dropFirst(5).dropLast()
                let parts = body.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 4 else { return nil }
                return Double(parts[3])
            }
            for prefix in ["color(", "oklab(", "lab(", "oklch(", "lch("] {
                if trimmed.hasPrefix(prefix), trimmed.hasSuffix(")") {
                    let body = trimmed.dropFirst(prefix.count).dropLast()
                    if let slashIdx = body.firstIndex(of: "/") {
                        let alphaStr = body[body.index(after: slashIdx)...].trimmingCharacters(in: .whitespaces)
                        if alphaStr.hasSuffix("%"), let pct = Double(alphaStr.dropLast()) {
                            return pct / 100.0
                        }
                        return Double(alphaStr)
                    }
                    return 1.0
                }
            }
            return nil
        }

        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(KoolearnPurifier.makeStyleUserScript(initiallyEnabled: true))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600), configuration: config)
        let navDelegate = FinishNavigationDelegate()
        webView.navigationDelegate = navDelegate

        let html = """
        <!doctype html>
        <html>
        <head>
          <style>
            .style_full-lyric-wrap__e2rzu .style_paragraph__v64bT .style_item__nwAlD { position: relative; display: flex; }
            .style_full-lyric-wrap__e2rzu .style_paragraph__v64bT .style_item__nwAlD .style_defaultText__8JJoe {
              width: 100%; height: 100%; background: #f7f9fc; color: #777; position: absolute; left: 0; top: 0;
            }
            .style_full-lyric-wrap__e2rzu .style_paragraph__v64bT .style_item__nwAlD.style_active__fo_vd .style_defaultText__8JJoe {
              background: #e5e7f7;
            }
            .style_full-lyric-wrap__e2rzu .style_paragraph__v64bT .style_item__nwAlD.style_pause__iDRQW .style_defaultText__8JJoe {
              background: #e5e7f7;
            }
            .style_simple-lyric-wrap__Zyifu .style_lyric-warp__q4Q7r .style_lyric-text__ewz2c .style_defaultText__nAC5s {
              width: 100%; height: 100%; background: #f5f8fc; color: #6766dd; position: absolute; left: 0; top: 0;
            }
          </style>
        </head>
        <body>
          <div id="__next">
            <div class="style_full-lyric-wrap__e2rzu">
              <ul class="style_paragraph__v64bT">
                <li class="style_item__nwAlD">
                  <div class="style_text__qVj1L"><p class="style_english__Xx7hw">Sentence 1</p></div>
                  <div id="idle-mask" class="style_defaultText__8JJoe"><p>点击显示原文</p></div>
                </li>
                <li class="style_item__nwAlD style_isPlayed__eqshM style_active__fo_vd">
                  <div class="style_text__qVj1L"><p class="style_english__Xx7hw">Sentence 2</p></div>
                  <div id="active-mask" class="style_defaultText__8JJoe"><p>点击显示原文</p></div>
                </li>
                <li class="style_item__nwAlD style_isPlayed__eqshM style_pause__iDRQW">
                  <div class="style_text__qVj1L"><p class="style_english__Xx7hw">Sentence 3</p></div>
                  <div id="pause-mask" class="style_defaultText__8JJoe"><p>点击显示原文</p></div>
                </li>
              </ul>
            </div>
            <div class="style_simple-lyric-wrap__Zyifu">
              <div class="style_lyric-warp__q4Q7r">
                <div class="style_lyric-text__ewz2c">
                  <p class="style_english__WYLEm">Sentence 1</p>
                  <div id="simple-mask" class="style_defaultText__nAC5s"><p>点击显示原文</p></div>
                </div>
              </div>
            </div>
          </div>
        </body>
        </html>
        """

        let baseURL = try XCTUnwrap(URL(string: "https://liuxue.koolearn.com/ielts/listen/lyric/?id=12153"))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            navDelegate.continuation = cont
            webView.loadHTMLString(html, baseURL: baseURL)
        }

        let probeJS = """
        (() => {
          const canvas = document.createElement("canvas");
          canvas.width = 1;
          canvas.height = 1;
          const ctx = canvas.getContext("2d");
          const read = (id) => {
            const el = document.getElementById(id);
            const cs = el ? getComputedStyle(el) : null;
            if (!cs) return null;
            ctx.clearRect(0, 0, 1, 1);
            ctx.fillStyle = cs.backgroundColor;
            ctx.fillRect(0, 0, 1, 1);
            const px = Array.from(ctx.getImageData(0, 0, 1, 1).data);
            return { bg: cs.backgroundColor, opacity: cs.opacity, display: cs.display, pixelAlpha: px[3] };
          };
          return {
            pure: document.documentElement.classList.contains("ielts-wb-pure"),
            idle: read("idle-mask"),
            active: read("active-mask"),
            pause: read("pause-mask"),
            simple: read("simple-mask")
          };
        })();
        """
        let raw = try await webView.evaluateJavaScript(probeJS)
        let dict = try XCTUnwrap(raw as? [String: Any])
        XCTAssertEqual(dict["pure"] as? Bool, true)

        var resolvedBGs: [String: String] = [:]
        for key in ["idle", "active", "pause", "simple"] {
            let entry = try XCTUnwrap(dict[key] as? [String: Any], "Missing \(key) mask style")
            let bg = try XCTUnwrap(entry["bg"] as? String)
            let opacity = try XCTUnwrap(entry["opacity"] as? String)
            let display = try XCTUnwrap(entry["display"] as? String)
            let pixelAlpha = try XCTUnwrap(entry["pixelAlpha"] as? Int)
            let alpha = try XCTUnwrap(parsedAlpha(from: bg), "Unparseable backgroundColor for \(key): \(bg)")
            XCTAssertEqual(alpha, 1.0, accuracy: 1e-6, "\(key) lyric mask must be 100% opaque, got \(bg)")
            XCTAssertEqual(pixelAlpha, 255, "\(key) lyric mask rasterized alpha must be 255, got \(pixelAlpha) for \(bg)")
            XCTAssertEqual(Double(opacity) ?? -1, 1.0, accuracy: 1e-6, "\(key) lyric mask opacity must be 1")
            XCTAssertNotEqual(display, "none", "\(key) lyric mask must remain visible")
            resolvedBGs[key] = bg
        }

        XCTAssertEqual(resolvedBGs["active"], resolvedBGs["pause"])
        XCTAssertNotEqual(resolvedBGs["active"], resolvedBGs["idle"])
    }
}
