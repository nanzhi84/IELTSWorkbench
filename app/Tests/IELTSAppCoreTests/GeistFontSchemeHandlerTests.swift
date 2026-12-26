import Foundation
import WebKit
import XCTest
import IELTSViews
import IELTSWeb

final class GeistFontSchemeHandlerTests: XCTestCase {
    @MainActor
    private final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        private(set) var receivedResponse: URLResponse?
        private(set) var receivedData = Data()
        private(set) var didFinishCalled = false
        private(set) var receivedError: Error?

        init(request: URLRequest) {
            self.request = request
            super.init()
        }

        func didReceive(_ response: URLResponse) {
            receivedResponse = response
        }

        func didReceive(_ data: Data) {
            receivedData.append(data)
        }

        func didFinish() {
            didFinishCalled = true
        }

        func didFailWithError(_ error: Error) {
            receivedError = error
        }
    }

    func testGeistFontRegistryExposesRawVariableFontData() throws {
        let data = try XCTUnwrap(GeistFontRegistry.variableFontData())
        XCTAssertEqual(data.count, 169_056)
        // TrueType / OpenType sfnt header for Geist[wght].ttf (0x00010000)
        XCTAssertEqual(Array(data.prefix(4)), [0x00, 0x01, 0x00, 0x00])
    }

    @MainActor
    func testSchemeHandlerServesRawFontWithImmutableCacheAndCORSHeaders() throws {
        let expectedBytes = try XCTUnwrap(GeistFontRegistry.variableFontData())
        XCTAssertEqual(expectedBytes.count, 169_056)

        let handler = GeistFontURLSchemeHandler(initialData: expectedBytes)
        let webView = WKWebView(frame: .zero)

        for origin in ["https://ielts.koolearn.com", "https://liuxue.koolearn.com"] {
            var request = URLRequest(url: GeistFontURLSchemeHandler.fontURL)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            let task = MockURLSchemeTask(request: request)

            handler.webView(webView, start: task)

            XCTAssertNil(task.receivedError)
            XCTAssertTrue(task.didFinishCalled)
            let httpResponse = try XCTUnwrap(task.receivedResponse as? HTTPURLResponse)
            XCTAssertEqual(httpResponse.statusCode, 200)
            XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Type"), "font/ttf")
            XCTAssertEqual(
                httpResponse.value(forHTTPHeaderField: "Cache-Control"),
                "public, max-age=31536000, immutable"
            )
            XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Length"), "169056")
            XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), origin)
            XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Vary"), "Origin")
            XCTAssertEqual(task.receivedData.count, 169_056)
            XCTAssertEqual(task.receivedData, expectedBytes)
        }
    }

    @MainActor
    func testSchemeHandlerRejectsUnknownPathsTraversalAndUntrustedOrigins() throws {
        let expectedBytes = try XCTUnwrap(GeistFontRegistry.variableFontData())
        let handler = GeistFontURLSchemeHandler(initialData: expectedBytes)
        let webView = WKWebView(frame: .zero)

        let invalidURLs = [
            "ielts-wb-asset://fonts/unknown.ttf",
            "ielts-wb-asset://fonts/Geist-Regular.ttf",
            "ielts-wb-asset://fonts/../geist-wght.ttf",
            "ielts-wb-asset://fonts/geist-wght.ttf?v=1",
            "ielts-wb-asset://other/geist-wght.ttf",
            "https://ielts.koolearn.com/geist-wght.ttf",
        ]

        for rawURL in invalidURLs {
            let url = try XCTUnwrap(URL(string: rawURL))
            let task = MockURLSchemeTask(request: URLRequest(url: url))
            handler.webView(webView, start: task)

            XCTAssertNotNil(task.receivedError, "Expected error for invalid URL: \(rawURL)")
            XCTAssertFalse(task.didFinishCalled, "Should not finish for invalid URL: \(rawURL)")
            XCTAssertNil(task.receivedResponse, "Should not emit response for invalid URL: \(rawURL)")
            XCTAssertTrue(task.receivedData.isEmpty)
        }

        let untrustedOrigins = [
            "https://evil.example.com",
            "http://ielts.koolearn.com",
            "https://ielts.koolearn.com.evil.com",
        ]
        for origin in untrustedOrigins {
            var request = URLRequest(url: GeistFontURLSchemeHandler.fontURL)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            let task = MockURLSchemeTask(request: request)
            handler.webView(webView, start: task)

            XCTAssertNotNil(task.receivedError, "Expected CORS rejection for origin: \(origin)")
            XCTAssertFalse(task.didFinishCalled)
            XCTAssertNil(task.receivedResponse)
        }
    }

    @MainActor
    func testMemoryPressureClearsCachedFontDataAndNextRequestReloadsLazily() throws {
        let expectedBytes = try XCTUnwrap(GeistFontRegistry.variableFontData())
        var loadCount = 0
        let handler = GeistFontURLSchemeHandler(fontDataLoader: {
            loadCount += 1
            return expectedBytes
        })

        // Pre-warm via configureFontData without hitting disk loader.
        handler.configureFontData(expectedBytes)
        XCTAssertTrue(handler.isFontDataCached)
        XCTAssertEqual(loadCount, 0)

        let firstResult = handler.buildResponse(for: URLRequest(url: GeistFontURLSchemeHandler.fontURL))
        guard case .success(let firstAsset) = firstResult else {
            return XCTFail("Expected cached font response to succeed")
        }
        XCTAssertEqual(firstAsset.data.count, 169_056)
        XCTAssertEqual(loadCount, 0)

        // Simulate memory pressure cache eviction.
        handler.clearCachedFontData()
        XCTAssertFalse(handler.isFontDataCached)

        // Next scheme request reloads lazily from disk/loader and re-populates cache.
        let reloadedResult = handler.buildResponse(for: URLRequest(url: GeistFontURLSchemeHandler.fontURL))
        guard case .success(let reloadedAsset) = reloadedResult else {
            return XCTFail("Expected lazy reload font response to succeed")
        }
        XCTAssertEqual(loadCount, 1)
        XCTAssertTrue(handler.isFontDataCached)
        XCTAssertEqual(reloadedAsset.data.count, 169_056)
        XCTAssertEqual(reloadedAsset.data, expectedBytes)

        // Verify KoolearnWebController.handleMemoryPressure() clears its handler cache too.
        let suiteName = "io.github.nanzhi84.IELTSWorkbench.geistFontTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let controller = KoolearnWebController(userDefaults: defaults)
        controller.configureGeistWebFont(data: expectedBytes)
        XCTAssertTrue(controller.geistFontSchemeHandler.isFontDataCached)

        controller.handleMemoryPressure()
        XCTAssertFalse(controller.geistFontSchemeHandler.isFontDataCached)

        // Next scheme request on controller's handler lazily reloads from bundle on disk.
        let controllerReload = controller.geistFontSchemeHandler.buildResponse(
            for: URLRequest(url: GeistFontURLSchemeHandler.fontURL)
        )
        guard case .success(let controllerAsset) = controllerReload else {
            return XCTFail("Expected controller scheme handler to lazily reload from disk")
        }
        XCTAssertTrue(controller.geistFontSchemeHandler.isFontDataCached)
        XCTAssertEqual(controllerAsset.data.count, 169_056)
    }

    func testFontFaceUserScriptAndFallbackMessageOriginGating() {
        let source = GeistFontURLSchemeHandler.fontFaceUserScriptSource
        XCTAssertLessThan(source.utf8.count, 4096)
        XCTAssertTrue(source.contains("ielts-wb-asset://fonts/geist-wght.ttf"))
        XCTAssertTrue(source.contains("font-weight: 400 700"))
        XCTAssertTrue(source.contains("font-display: swap"))
        XCTAssertTrue(source.contains("ielts.koolearn.com"))
        XCTAssertTrue(source.contains("liuxue.koolearn.com"))
        XCTAssertTrue(source.contains("securitypolicyviolation"))
        XCTAssertTrue(source.contains(GeistFontURLSchemeHandler.fallbackMessageHandlerName))
        XCTAssertFalse(source.contains("data:font/ttf;base64,"))

        let channel = GeistFontURLSchemeHandler.fallbackMessageHandlerName
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "ielts.koolearn.com", url: nil)
        ))
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com", url: nil)
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: false, scheme: "https", host: "ielts.koolearn.com", url: nil)
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "http", host: "ielts.koolearn.com", url: nil)
        ))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(
            name: channel,
            origin: WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "example.com", url: nil)
        ))
    }
}
