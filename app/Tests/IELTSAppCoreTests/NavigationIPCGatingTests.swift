import Foundation
import WebKit
import XCTest
import IELTSData
import IELTSWeb

@MainActor
private final class MockNavigationWebView: WKWebView {
    var stubURL: URL?
    var stubIsLoading: Bool = false

    override var url: URL? { stubURL }
    override var isLoading: Bool { stubIsLoading }

    init(url: URL?) {
        self.stubURL = url
        super.init(frame: .zero, configuration: WKWebViewConfiguration())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class NavigationIPCGatingTests: XCTestCase {
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        testDefaults = makeIsolatedUserDefaults(prefix: "io.github.nanzhi84.IELTSWorkbench.navIPCTests")
    }

    @MainActor
    private func makeController(pureMode: Bool = true) -> KoolearnWebController {
        testDefaults.set(pureMode, forKey: "ielts.workbench.web.isPureModeEnabled")
        let controller = KoolearnWebController(userDefaults: testDefaults)
        controller.isPracticeSurfaceVisible = true
        return controller
    }

    private func isGeistFontScript(_ script: String) -> Bool {
        script.contains("data:font/ttf;base64,")
    }

    private func nonFontScripts(from scripts: [String]) -> [String] {
        scripts.filter { !isGeistFontScript($0) }
    }

    @MainActor
    func testCommitSkipsPureModeSyncWhenUserScriptsMatchAndToggleAppliesImmediately() {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/read/1001.html")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var scripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            scripts.append(script)
            return (nil, nil)
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        let commitScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(commitScripts.count, 0, "Commit must not run togglePureModeJS when user scripts already match")

        // Toggling Pure Mode on a live page must still update user scripts and run togglePureModeJS immediately.
        controller.applyPureModeForTesting(false, in: webView)
        let toggleScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(toggleScripts.count, 1)
        XCTAssertTrue(toggleScripts[0].contains("__ieltsWorkbenchSetPureMode") || toggleScripts[0].contains("ielts-wb-pure"))
        XCTAssertFalse(webView.configuration.userContentController.userScripts.isEmpty)
    }

    @MainActor
    func testCommitReSyncsPureModeAfterSessionToggleToGuardBFCache() {
        let controller = makeController(pureMode: false)
        let pageA = URL(string: "https://liuxue.koolearn.com/ielts/read/1001.html")!
        let pageB = URL(string: "https://liuxue.koolearn.com/ielts/read/1002.html")!
        let webView = MockNavigationWebView(url: pageA)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: false
        )

        var scripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            scripts.append(script)
            return (nil, nil)
        }

        // Initial load of Page A with Pure Mode OFF: no commit-time IPC needed.
        controller.handleNavigationCommittedForTesting(in: webView)
        XCTAssertEqual(nonFontScripts(from: scripts).count, 0)

        // Navigate to Page B and toggle Pure Mode ON during the session.
        webView.stubURL = pageB
        controller.handleNavigationCommittedForTesting(in: webView)
        controller.isPureModeEnabled = true
        controller.applyPureModeForTesting(true, in: webView)
        scripts.removeAll()

        // Hit Back to BFCache-restored Page A: WKUserScripts do not re-run, so commit MUST run togglePureModeJS.
        webView.stubURL = pageA
        controller.handleNavigationCommittedForTesting(in: webView)
        let bfcacheScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(bfcacheScripts.count, 1, "Commit after an in-session Pure Mode toggle must re-sync BFCache-restored pages")
        XCTAssertTrue(bfcacheScripts[0].contains("__ieltsWorkbenchSetPureMode") || bfcacheScripts[0].contains("ielts-wb-pure"))
    }

    @MainActor
    func testNavigationFinishCoalescesNormalHighlightRouteIntoOneIPC() {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/read/1001.html")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var scripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            scripts.append(script)
            return (
                #"{"installed":true,"highlights":{"count":4},"login":{"logged_in":true,"confidence":"dom_positive","reason":"dom_logged_in","source":"dom_positive"}}"#,
                nil
            )
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        let navScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(navScripts.count, 1, "Normal highlight-eligible page load must run exactly 1 coalesced IPC")
        XCTAssertTrue(navScripts[0].contains("window.__ieltsWorkbenchBridge.__installed"))
        XCTAssertTrue(navScripts[0].contains("getPageHighlightState"))
        XCTAssertTrue(navScripts[0].contains("detectLoginState"))
        XCTAssertEqual(controller.selectionState.pageHighlightCount, 4)
        XCTAssertTrue(controller.isLoggedIn)
        XCTAssertTrue(controller.hasResolvedLoginState)
    }

    @MainActor
    func testNavigationFinishCoalescesResultRouteIntoSingleIPCHop() {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/read/result/?id=2048")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var scripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            scripts.append(script)
            return (
                #"{"installed":true,"route_synced":true,"highlights":{"count":2},"login":{"logged_in":true,"confidence":"dom_positive","reason":"dom_logged_in"}}"#,
                nil
            )
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        let navScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(navScripts.count, 1, "Auto-capture result route must sync bridge, route, highlights, and login in 1 IPC hop")
        XCTAssertTrue(navScripts[0].contains("if (true && typeof b.syncRouteFromHost === \"function\")"))
        XCTAssertTrue(navScripts[0].contains("if (true && typeof b.getPageHighlightState === \"function\")"))
        XCTAssertEqual(controller.selectionState.pageHighlightCount, 2)
    }

    @MainActor
    func testMissingBridgeInjectsLateBridgeAndReplaysCoalescedSyncOnce() async throws {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/listen/result/?id=3001")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var bridgeInstalled = false
        var coalescedCalls = 0
        var lateInjectCalls = 0
        controller.jsEvaluatorForTesting = { script, _ in
            if self.isGeistFontScript(script) { return (nil, nil) }
            if script.contains("out.route_synced") {
                coalescedCalls += 1
                if !bridgeInstalled {
                    return (#"{"installed":false}"#, nil)
                }
                return (
                    #"{"installed":true,"route_synced":true,"highlights":{"count":5},"login":{"logged_in":true,"confidence":"dom_positive","reason":"dom_logged_in"}}"#,
                    nil
                )
            }
            lateInjectCalls += 1
            bridgeInstalled = true
            return ("ok", nil)
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        try await Task.sleep(for: .milliseconds(50), clock: .suspending)

        XCTAssertEqual(lateInjectCalls, 1)
        XCTAssertEqual(coalescedCalls, 2, "Must run initial coalesced check plus exactly 1 replay after late bridge injection")
        XCTAssertEqual(controller.selectionState.pageHighlightCount, 5)
        XCTAssertTrue(controller.isLoggedIn)
    }

    @MainActor
    func testMissingBridgeInjectionFailureReportsBridgeNotLoaded() async throws {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/read/result/?id=4001")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var failureEvents: [AutoCaptureFailureEvent] = []
        controller.onAutoCaptureFailed = { failureEvents.append($0) }

        controller.jsEvaluatorForTesting = { script, _ in
            if self.isGeistFontScript(script) { return (nil, nil) }
            if script.contains("out.route_synced") {
                return (#"{"installed":false}"#, nil)
            }
            return (nil, NSError(domain: "TestBridgeError", code: 1, userInfo: [NSLocalizedDescriptionKey: "inject_boom"]))
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        try await Task.sleep(for: .milliseconds(50), clock: .suspending)

        XCTAssertEqual(failureEvents.count, 1)
        XCTAssertEqual(failureEvents[0].reason, "bridge_not_loaded")
    }

    @MainActor
    func testStaleNavigationGenerationIgnoresCoalescedCallback() {
        let controller = makeController(pureMode: true)
        let url = URL(string: "https://liuxue.koolearn.com/ielts/read/5001.html")!
        let webView = MockNavigationWebView(url: url)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var simulatedNewNav = false
        controller.jsEvaluatorForTesting = { script, wv in
            if self.isGeistFontScript(script) { return (nil, nil) }
            if !simulatedNewNav {
                simulatedNewNav = true
                // Advance navigationGeneration while the IPC is in flight.
                controller.handleNavigationCommittedForTesting(in: wv)
            }
            return (#"{"installed":true,"highlights":{"count":9}}"#, nil)
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        XCTAssertEqual(controller.selectionState.pageHighlightCount, 0, "Stale navigation result must not overwrite highlight count")
    }

    @MainActor
    func testObservedURLChangeCoalescesSPAHighlightAndRouteSyncIntoOneIPC() {
        let controller = makeController(pureMode: true)
        let startURL = URL(string: "https://liuxue.koolearn.com/ielts/read/6001.html")!
        let resultURL = URL(string: "https://liuxue.koolearn.com/ielts/read/result/?id=6001")!
        let webView = MockNavigationWebView(url: startURL)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var scripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            scripts.append(script)
            return (#"{"installed":true,"route_synced":true,"highlights":{"count":3}}"#, nil)
        }

        controller.handleObservedURLChangeForTesting(startURL, in: webView)
        scripts.removeAll()

        webView.stubURL = resultURL
        controller.handleObservedURLChangeForTesting(resultURL, in: webView)

        let spaScripts = nonFontScripts(from: scripts)
        XCTAssertEqual(spaScripts.count, 1, "SPA transition to result route must coalesce highlight and route sync into 1 IPC")
        XCTAssertTrue(spaScripts[0].contains("if (true && typeof b.syncRouteFromHost === \"function\")"))
        XCTAssertTrue(spaScripts[0].contains("if (true && typeof b.getPageHighlightState === \"function\")"))
        XCTAssertEqual(controller.selectionState.pageHighlightCount, 3)
    }

    @MainActor
    func testLateBridgeReplayUpgradesSyncRouteWhenURLMovesToResultRoute() async throws {
        let controller = makeController(pureMode: true)
        let answerURL = URL(string: "https://liuxue.koolearn.com/ielts/read/answer/?id=3002")!
        let resultURL = URL(string: "https://liuxue.koolearn.com/ielts/read/result/?id=3002")!
        let webView = MockNavigationWebView(url: answerURL)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true
        )

        var bridgeInstalled = false
        var coalescedScripts: [String] = []
        controller.jsEvaluatorForTesting = { script, wv in
            if self.isGeistFontScript(script) { return (nil, nil) }
            if script.contains("out.route_synced") {
                coalescedScripts.append(script)
                if !bridgeInstalled {
                    return (#"{"installed":false}"#, nil)
                }
                return (#"{"installed":true,"route_synced":true,"highlights":{"count":1}}"#, nil)
            }
            bridgeInstalled = true
            // Simulate SPA transition onto a result URL while late bridge injection is running.
            (wv as? MockNavigationWebView)?.stubURL = resultURL
            return ("ok", nil)
        }

        controller.handleNavigationCommittedForTesting(in: webView)
        controller.handleNavigationFinishedForTesting(in: webView)

        try await Task.sleep(for: .milliseconds(50), clock: .suspending)

        XCTAssertEqual(coalescedScripts.count, 2)
        XCTAssertTrue(coalescedScripts[0].contains("if (false && typeof b.syncRouteFromHost === \"function\")"))
        XCTAssertTrue(coalescedScripts[1].contains("if (true && typeof b.syncRouteFromHost === \"function\")"))
    }

    @MainActor
    func testLoginStateCheckDelaysPreserveHydrationDeadlineAndAvoidDuplicateAwaitingPoll() {
        let piggybackedStandard = KoolearnWebController.loginStateCheckDelays(awaitingLogin: false, afterPiggyback: true)
        XCTAssertEqual(piggybackedStandard, [.milliseconds(1200), .milliseconds(2500)])

        let nonPiggybackedStandard = KoolearnWebController.loginStateCheckDelays(awaitingLogin: false, afterPiggyback: false)
        XCTAssertEqual(nonPiggybackedStandard, [.milliseconds(250), .milliseconds(1250), .milliseconds(2500)])

        let piggybackedAwaiting = KoolearnWebController.loginStateCheckDelays(awaitingLogin: true, afterPiggyback: true)
        XCTAssertEqual(piggybackedAwaiting, [.milliseconds(600), .milliseconds(1200), .milliseconds(1700)])

        let nonPiggybackedAwaiting = KoolearnWebController.loginStateCheckDelays(awaitingLogin: true, afterPiggyback: false)
        XCTAssertEqual(nonPiggybackedAwaiting, [.zero, .milliseconds(600), .milliseconds(1200), .milliseconds(1700)])
    }

    @MainActor
    func testInstallUserScriptsAndGetOrCreateWebViewDoNotBlockOnCaptureBridgeDiskIO() async throws {
        let gate = DispatchSemaphore(value: 0)
        let testBridgeSource = "window.__testAsyncBridgeLoaded = true;"
        KoolearnWebController.resetCaptureBridgeCacheForTesting {
            _ = gate.wait(timeout: .now() + .seconds(2))
            return testBridgeSource
        }
        defer {
            gate.signal()
            KoolearnWebController.resetCaptureBridgeCacheForTesting()
        }

        let controller = makeController(pureMode: true)
        let allowedURL = URL(string: "https://liuxue.koolearn.com/ielts/read/answer/?id=9901")!
        let mockWebView = MockNavigationWebView(url: allowedURL)
        mockWebView.stubIsLoading = false

        var evaluatedScripts: [String] = []
        controller.jsEvaluatorForTesting = { script, _ in
            evaluatedScripts.append(script)
            return ("ok", nil)
        }

        let createElapsed = ContinuousClock().measure {
            _ = controller.getOrCreateWebViewForTesting()
        }
        XCTAssertLessThan(
            createElapsed,
            .milliseconds(150),
            "getOrCreateWebView must not block @MainActor on capture bridge disk I/O"
        )

        let installElapsed = ContinuousClock().measure {
            controller.installUserScriptsForTesting(
                on: mockWebView.configuration.userContentController,
                pureModeEnabled: true,
                webView: mockWebView
            )
        }
        XCTAssertLessThan(
            installElapsed,
            .milliseconds(150),
            "installUserScripts must not block @MainActor on capture bridge disk I/O"
        )
        XCTAssertEqual(
            mockWebView.configuration.userContentController.userScripts.count,
            2,
            "KoolearnPurifier user scripts must be attached immediately while bridge script loads"
        )

        gate.signal()

        let attachedAndInjected = await IELTSTestSupport.waitUntil {
            mockWebView.configuration.userContentController.userScripts.count == 3
                && evaluatedScripts.contains { $0.contains(testBridgeSource) }
        }
        XCTAssertTrue(
            attachedAndInjected,
            "Bridge user script should attach and late-inject onto an already-loaded allowed practice URL"
        )
    }

    @MainActor
    func testMissingCaptureBridgeOnDiskRecordsHealthEventOnceAfterAsyncLoad() async throws {
        KoolearnWebController.resetCaptureBridgeCacheForTesting { nil }
        defer { KoolearnWebController.resetCaptureBridgeCacheForTesting() }

        let tempDir = try makeTempDirectory(prefix: "missing-capture-bridge")
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "missing_bridge",
            sessionId: "sess-missing-bridge"
        )
        let controller = makeController(pureMode: true)
        controller.observabilityRecorder = recorder

        let webView = MockNavigationWebView(url: URL(string: "https://liuxue.koolearn.com/ielts/read/1001.html")!)
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: true,
            webView: webView
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var recorded = false
        while ContinuousClock.now < deadline {
            _ = await recorder.flushNow()
            let events = (try? db.fetchObservabilityEvents(eventType: "web_health", limit: 20)) ?? []
            if events.contains(where: { $0.entity_id == "capture_bridge_missing_on_disk" }) {
                recorded = true
                break
            }
            try await Task.sleep(for: .milliseconds(15), clock: .suspending)
        }
        XCTAssertTrue(recorded, "Missing capture bridge on disk should record capture_bridge_missing_on_disk")

        // Subsequent installUserScripts must not duplicate capture_bridge_missing_on_disk.
        controller.installUserScriptsForTesting(
            on: webView.configuration.userContentController,
            pureModeEnabled: false,
            webView: webView
        )
        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(eventType: "web_health", limit: 20)
            .filter { $0.entity_id == "capture_bridge_missing_on_disk" }
        XCTAssertEqual(events.count, 1, "capture_bridge_missing_on_disk must be recorded only once")
    }
}
