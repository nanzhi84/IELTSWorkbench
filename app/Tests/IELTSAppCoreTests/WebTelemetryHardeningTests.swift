import AVFoundation
import Foundation
import WebKit
import XCTest
import IELTSData
import IELTSWeb

final class WebTelemetryHardeningTests: XCTestCase {
    private var tempDir: URL!
    private var defaultsSuiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let uuid = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-web-telemetry-hardening-\(uuid)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        defaultsSuiteName = "io.github.nanzhi84.IELTSWorkbench.webTelemetryTests.\(uuid)"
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

    private func decodeMeta(_ metaJSON: String?) -> [String: String] {
        guard let metaJSON, let data = metaJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in obj {
            if let str = value as? String {
                result[key] = str
            } else {
                result[key] = "\(value)"
            }
        }
        return result
    }

    func testMediaCaptureTypeNameAndDenialReasonClassification() {
        XCTAssertEqual(KoolearnWebController.mediaCaptureTypeName(.camera), "camera")
        XCTAssertEqual(KoolearnWebController.mediaCaptureTypeName(.microphone), "microphone")
        XCTAssertEqual(KoolearnWebController.mediaCaptureTypeName(.cameraAndMicrophone), "camera_and_microphone")

        // Origin or capture type rejected before AVAuthorizationStatus checks.
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "http", host: "liuxue.koolearn.com", type: .microphone, authorizationStatus: .authorized
            ),
            "origin_or_type_denied"
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "evil.example.com", type: .microphone, authorizationStatus: .authorized
            ),
            "origin_or_type_denied"
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "liuxue.koolearn.com", type: .camera, authorizationStatus: .authorized
            ),
            "origin_or_type_denied"
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "liuxue.koolearn.com", type: .cameraAndMicrophone, authorizationStatus: .authorized
            ),
            "origin_or_type_denied"
        )

        // Allowed origin + microphone checks AVAuthorizationStatus.
        XCTAssertNil(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "liuxue.koolearn.com", type: .microphone, authorizationStatus: .authorized
            )
        )
        XCTAssertNil(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "ielts.koolearn.com", type: .microphone,
                authorizationStatus: .notDetermined, requestAccessGranted: true
            )
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "ielts.koolearn.com", type: .microphone,
                authorizationStatus: .notDetermined, requestAccessGranted: false
            ),
            "av_access_denied"
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "liuxue.koolearn.com", type: .microphone, authorizationStatus: .denied
            ),
            "av_status_denied"
        )
        XCTAssertEqual(
            KoolearnWebController.mediaCaptureDenialReason(
                protocol: "https", host: "liuxue.koolearn.com", type: .microphone, authorizationStatus: .restricted
            ),
            "av_status_restricted"
        )
    }

    @MainActor
    func testRecordMediaCaptureDeniedEmitsSanitizedWebHealthAndRecentError() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "media_capture_denied")
        let sensitiveURL = URL(string: "https://liuxue.koolearn.com/ielts/speak/test/?token=super_secret_tok&id=42")!

        controller.recordMediaCaptureDeniedEvent(
            protocol: "HTTPS",
            host: "liuxue.koolearn.com?access_key=leak123",
            type: .microphone,
            reason: "av_status_denied",
            url: sensitiveURL
        )

        let recentErrors = recorder.recentErrorEvents(limit: 10)
        XCTAssertEqual(recentErrors.count, 1)
        XCTAssertEqual(recentErrors[0].source, "web:media_capture")
        XCTAssertEqual(recentErrors[0].code, "media_capture_av_status_denied")
        XCTAssertTrue(recentErrors[0].message.contains("av_status_denied"))
        XCTAssertTrue(recentErrors[0].message.contains("type=microphone"))
        XCTAssertFalse(recentErrors[0].message.contains("leak123"))

        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(eventType: ObsUIEventType.webHealth.rawValue)
        let mediaEvents = events.filter { $0.entity_type == "media_capture" && $0.entity_id == "media_capture_denied" }
        XCTAssertEqual(mediaEvents.count, 1)

        let meta = decodeMeta(mediaEvents[0].meta_json)
        XCTAssertEqual(meta["event"], "media_capture_denied")
        XCTAssertEqual(meta["reason"], "av_status_denied")
        XCTAssertEqual(meta["capture_type"], "microphone")
        XCTAssertEqual(meta["origin_scheme"], "https")
        XCTAssertFalse((meta["origin_host"] ?? "").contains("leak123"))
        XCTAssertFalse((meta["url"] ?? "").contains("super_secret_tok"))

        // Calling without an attached recorder must remain safe (OSLog still executes before recorder guard).
        controller.observabilityRecorder = nil
        controller.recordMediaCaptureDeniedEvent(
            protocol: "https",
            host: "liuxue.koolearn.com",
            type: .camera,
            reason: "origin_or_type_denied",
            url: sensitiveURL
        )
    }

    @MainActor
    func testPureModeMarketingRedirectPolicyAndThrottleTelemetry() async throws {
        let (controller, db, recorder) = try makeControllerAndDB(name: "marketing_redirect_policy")
        let marketingURL = URL(string: "https://ielts.koolearn.com/index.html?token=marketing_secret")!
        let practiceURL = URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/?id=10")!

        // Pure Mode disabled: no redirect and no navigation_policy event.
        controller.setPureMode(false)
        XCTAssertFalse(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: true, isPopup: false))
        XCTAssertFalse(controller.redirectMarketingEntryIfNeeded(url: marketingURL, in: nil, checkThrottle: true))

        // Enable Pure Mode: non-marketing URL and subframe URL are ignored.
        controller.setPureMode(true)
        XCTAssertFalse(controller.evaluateMarketingRedirectPolicy(url: practiceURL, isMainFrame: true, isPopup: false))
        XCTAssertFalse(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: false, isPopup: false))

        // First 3 redirects within 10s succeed (1 entry + 1 popup + 1 in-page).
        XCTAssertTrue(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: true, isPopup: false))
        XCTAssertTrue(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: true, isPopup: true))
        XCTAssertTrue(controller.redirectMarketingEntryIfNeeded(url: marketingURL, in: nil, checkThrottle: true))

        // Subsequent redirects within 10s hit the 3-in-10s throttle and emit throttled telemetry.
        XCTAssertFalse(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: true, isPopup: false))
        XCTAssertFalse(controller.evaluateMarketingRedirectPolicy(url: marketingURL, isMainFrame: true, isPopup: true))
        XCTAssertTrue(controller.redirectMarketingEntryIfNeeded(url: marketingURL, in: nil, checkThrottle: true))

        // checkThrottle == false bypasses throttle and records redirected.
        XCTAssertTrue(controller.redirectMarketingEntryIfNeeded(url: marketingURL, in: nil, checkThrottle: false))

        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(eventType: ObsUIEventType.webHealth.rawValue)
            .filter { $0.entity_type == "navigation_policy" }
            .sorted { $0.id < $1.id }

        let entityIDs = events.compactMap(\.entity_id)
        XCTAssertEqual(
            entityIDs,
            [
                "marketing_entry_redirected",
                "marketing_popup_redirected",
                "marketing_inpage_redirected",
                "marketing_entry_redirect_throttled",
                "marketing_popup_redirect_throttled",
                "marketing_inpage_redirect_throttled",
                "marketing_inpage_redirected",
            ]
        )

        for event in events {
            let meta = decodeMeta(event.meta_json)
            XCTAssertFalse((meta["url"] ?? "").contains("marketing_secret"), "Marketing URL token must be sanitized")
            XCTAssertEqual(meta["is_main_frame"], "true")
            let expectedPopup = (event.entity_id ?? "").contains("_popup_") ? "true" : "false"
            XCTAssertEqual(meta["is_popup"], expectedPopup)
        }
    }
}
