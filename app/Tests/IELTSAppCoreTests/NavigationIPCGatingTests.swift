import Foundation
import WebKit
import XCTest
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
    private var defaultsSuiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaultsSuiteName = "io.github.nanzhi84.IELTSWorkbench.navIPCTests.\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        if let suite = defaultsSuiteName {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuiteName = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func makeController(pureMode: Bool = true) -> KoolearnWebController {
        let defaults = UserDefaults(suiteName: defaultsSuiteName) ?? .standard
        defaults.set(pureMode, forKey: "ielts.workbench.web.isPureModeEnabled")
        let controller = KoolearnWebController(userDefaults: defaults)
        controller.isPracticeSurfaceVisible = true
        return controller
    }

    private func nonFontScripts(from scripts: [String]) -> [String] {
        scripts.filter { !$0.contains("ielts-wb-geist-font") }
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
            if script.contains("ielts-wb-geist-font") { return (nil, nil) }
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
            if script.contains("ielts-wb-geist-font") { return (nil, nil) }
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
            if script.contains("ielts-wb-geist-font") { return (nil, nil) }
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
    func testLoginStateCheckDelaysUseSingleFallbackForStandardLoadsAndPreserveAwaitingLogin() {
        let standardDelays = KoolearnWebController.loginStateCheckDelays(awaitingLogin: false)
        XCTAssertEqual(standardDelays.count, 1, "Standard unsettled load must schedule at most 1 delayed fallback check")
        XCTAssertGreaterThan(standardDelays[0], .zero)

        let awaitingDelays = KoolearnWebController.loginStateCheckDelays(awaitingLogin: true)
        XCTAssertEqual(awaitingDelays.count, 4, "awaitingLogin flow must preserve multi-step login checks")
        XCTAssertEqual(awaitingDelays.first, .zero)
    }
}
