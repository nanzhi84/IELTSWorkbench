import AppKit
import AVFoundation
import Combine
import Foundation
import IELTSData
import os
import SwiftUI
import WebKit

public enum KoolearnPracticeTab: String, CaseIterable, Identifiable, Sendable {
    case cambridge, mock, zhenjing
    public var id: String { rawValue }
    public var title: String { self == .cambridge ? "雅思真题" : (self == .mock ? "雅思模考" : "雅思真经") }
    public static func cambridgeURL(for skill: Skill) -> URL {
        let slug: String = switch skill {
        case .listening: "listen"
        case .reading: "read"
        case .writing: "write"
        case .speaking: "speak"
        }
        return URL(string: "https://liuxue.koolearn.com/ielts/practice/\(slug)/")!
    }
    public var url: URL {
        switch self {
        case .cambridge: Self.cambridgeURL(for: .listening)
        case .mock: URL(string: "https://liuxue.koolearn.com/ielts/newmock/")!
        case .zhenjing: URL(string: "https://liuxue.koolearn.com/ielts/practice/practical/write/")!
        }
    }
}

public enum KoolearnLoginSignalConfidence: String, Sendable {
    case authoritative, none
    case domPositive = "dom_positive"
    case domHeaderLogout = "dom_header_logout"
    case domLogoutTransition = "dom_logout_transition"
    case domSidebarLogout = "dom_sidebar_logout"
}

public struct WebScriptMessageOrigin: Equatable, Sendable {
    public let isMainFrame: Bool
    public let scheme: String
    public let host: String
    public let url: URL?

    public init(isMainFrame: Bool, scheme: String, host: String, url: URL? = nil) {
        self.isMainFrame = isMainFrame
        self.scheme = scheme
        self.host = host
        self.url = url
    }
}

public enum WebNavigationDecision: Equatable, Sendable {
    case allow
    case openExternally
    case cancel
}

public struct AutoCaptureFailureEvent: Equatable, Sendable {
    public let reason, url, pageKind, fingerprint: String
    public let retries: Int
    public var triggerSource: String = "", detail: String = ""
    public var bridgeDiagnostics: [String: Int] = [:]
    public var attemptGroupID: String? = nil
    public var routeToDispatchMs: Double? = nil
    public var recentErrors: [CaptureBridgeRecentError] = []

    public init(
        reason: String, url: String, pageKind: String, fingerprint: String, retries: Int,
        triggerSource: String = "", bridgeDiagnostics: [String: Int] = [:], detail: String = "",
        attemptGroupID: String? = nil, routeToDispatchMs: Double? = nil, recentErrors: [CaptureBridgeRecentError] = []
    ) {
        self.reason = reason; self.url = url; self.pageKind = pageKind; self.fingerprint = fingerprint; self.retries = retries
        self.triggerSource = triggerSource; self.bridgeDiagnostics = bridgeDiagnostics; self.detail = detail
        self.attemptGroupID = attemptGroupID; self.routeToDispatchMs = routeToDispatchMs; self.recentErrors = recentErrors
    }
}

public struct CaptureRunContext: Sendable {
    public let runId, sourceUrl, pageKind, captureFingerprint, triggerSource: String
    public let completenessTier, payloadBytes: Int
    public let parseMs: Double
    public let parseErrorCode, parseErrorDetail, attemptGroupID, parseSource, priorFailureSummary: String?
    public let parseDiagnostics: [CaptureParseDiagnostic]
    public let bridgeDiagnostics: [String: Int]
    public let rawPayloadData: Data?
    public let routeToDispatchMs, jsCaptureMs, evalJsMs: Double?
    public let recentBridgeErrors: [CaptureBridgeRecentError]
    public let parseMeta: [String: String]
    public let prePersistedRawCaptureID: Int64?
    public let traceContext: ObsTraceContext?

    public init(
        runId: String = UUID().uuidString.lowercased(), sourceUrl: String, pageKind: String,
        captureFingerprint: String = "", triggerSource: String = "unknown",
        completenessTier: Int = 0, parseMs: Double = 0, payloadBytes: Int = 0,
        parseErrorCode: String? = nil, parseErrorDetail: String? = nil,
        parseDiagnostics: [CaptureParseDiagnostic] = [], bridgeDiagnostics: [String: Int] = [:],
        rawPayloadData: Data? = nil, attemptGroupID: String? = nil, parseSource: String? = nil,
        routeToDispatchMs: Double? = nil, jsCaptureMs: Double? = nil, evalJsMs: Double? = nil,
        recentBridgeErrors: [CaptureBridgeRecentError] = [], parseMeta: [String: String] = [:],
        priorFailureSummary: String? = nil, prePersistedRawCaptureID: Int64? = nil,
        traceContext: ObsTraceContext? = nil
    ) {
        func nonEmpty(_ s: String?) -> String? { let t = s?.webTrimmed; return (t?.isEmpty == false) ? t : nil }
        func nonNeg(_ v: Double?) -> Double? { v.flatMap { $0.isFinite ? max(0, $0) : nil } }
        self.runId = runId.isEmpty ? UUID().uuidString.lowercased() : runId
        self.sourceUrl = sourceUrl; self.pageKind = pageKind; self.captureFingerprint = captureFingerprint
        self.triggerSource = triggerSource.isEmpty ? "unknown" : triggerSource
        self.completenessTier = max(0, completenessTier); self.parseMs = max(0, parseMs.isFinite ? parseMs : 0)
        self.payloadBytes = max(0, payloadBytes); self.parseErrorCode = parseErrorCode; self.parseErrorDetail = parseErrorDetail
        self.parseDiagnostics = parseDiagnostics; self.bridgeDiagnostics = bridgeDiagnostics; self.rawPayloadData = rawPayloadData
        self.attemptGroupID = nonEmpty(attemptGroupID); self.parseSource = nonEmpty(parseSource)
        self.routeToDispatchMs = nonNeg(routeToDispatchMs); self.jsCaptureMs = nonNeg(jsCaptureMs); self.evalJsMs = nonNeg(evalJsMs)
        self.recentBridgeErrors = recentBridgeErrors; self.parseMeta = parseMeta
        self.priorFailureSummary = nonEmpty(priorFailureSummary); self.prePersistedRawCaptureID = prePersistedRawCaptureID
        self.traceContext = traceContext
    }

    fileprivate init(
        runId: String, sourceUrl: String, fingerprint: String, triggerSource: String, payloadData: Data,
        parseResult: CaptureParseResult, evalJsMs: Double? = nil, attemptGroupIDFallback: String? = nil,
        priorFailureSummary: String? = nil, prePersistedRawCaptureID: Int64? = nil,
        traceContext: ObsTraceContext? = nil
    ) {
        let t = parseResult.bridgeTelemetry
        var mergedMeta = parseResult.parseMeta
        if let t { for (k, v) in t.totalDiagnosticsMap where v > 0 { mergedMeta["bridge_\(k)"] = "\(v)" } }
        self.init(
            runId: runId, sourceUrl: sourceUrl, pageKind: parseResult.pageKind, captureFingerprint: fingerprint,
            triggerSource: triggerSource, completenessTier: t?.completenessTier ?? 0,
            parseMs: parseResult.parseMs, payloadBytes: payloadData.count, parseErrorCode: parseResult.errorCode,
            parseErrorDetail: parseResult.errorDetail, parseDiagnostics: parseResult.diagnostics,
            bridgeDiagnostics: t?.diagnosticsMap ?? [:], rawPayloadData: payloadData,
            attemptGroupID: t?.attemptGroupID ?? attemptGroupIDFallback, parseSource: parseResult.parseSource,
            routeToDispatchMs: t?.routeToDispatchMs, jsCaptureMs: t?.jsCaptureMs, evalJsMs: evalJsMs,
            recentBridgeErrors: t?.recentErrors ?? [], parseMeta: mergedMeta,
            priorFailureSummary: priorFailureSummary, prePersistedRawCaptureID: prePersistedRawCaptureID,
            traceContext: traceContext
        )
    }

    public func makeMetaJSON(extra: [String: String] = [:]) -> String? {
        var meta = parseMeta
        if !triggerSource.isEmpty && triggerSource != "unknown" { meta["trigger_source"] = triggerSource }
        if completenessTier > 0 { meta["completeness_tier"] = "\(completenessTier)" }
        for (k, v) in [("route_to_dispatch_ms", routeToDispatchMs), ("js_capture_ms", jsCaptureMs), ("eval_js_ms", evalJsMs)] {
            if let v { meta[k] = String(format: "%.2f", v) }
        }
        if !recentBridgeErrors.isEmpty, let encoded = ObsCompactJSON.encode(recentBridgeErrors) { meta["recent_bridge_errors"] = encoded }
        if let priorFailureSummary, !priorFailureSummary.isEmpty { meta["prior_failure"] = priorFailureSummary }
        if let prePersistedRawCaptureID { meta["pre_persisted_raw_capture_id"] = "\(prePersistedRawCaptureID)" }
        for (k, v) in bridgeDiagnostics where v > 0 { meta["bridge_\(k)"] = "\(v)" }
        if let traceContext { for (k, v) in traceContext.metaFields() { meta[k] = v } }
        for (k, v) in extra { meta[k] = v }
        for k in ["attempt_group_id", "parse_source", "saved_log_id", "target_table"] { meta.removeValue(forKey: k) }
        return ObsCompactJSON.encodeDictionary(meta)
    }
}

internal enum KoolearnWebError: Error, LocalizedError, Sendable {
    case webViewNotReady, bridgeNotLoaded, captureEvaluationFailed(String), invalidCapturePayload

    var errorDescription: String? {
        switch self {
        case .webViewNotReady: return "刷题浏览器尚未初始化，请稍后再试。"
        case .bridgeNotLoaded: return "页面抓取脚本尚未就绪，请刷新页面后重试。"
        case .captureEvaluationFailed(let detail): return "执行页面抓取失败：\(detail)"
        case .invalidCapturePayload: return "页面返回的数据无法解析为有效 JSON。"
        }
    }
}

@MainActor
public final class KoolearnLoadProgressState: ObservableObject {
    @Published public var isLoading: Bool = false
    @Published public var estimatedProgress: Double = 0
    func updateLoading(_ value: Bool) { if isLoading != value { isLoading = value } }
    func updateEstimatedProgress(_ raw: Double) {
        let clamped = raw.isFinite ? min(max(raw, 0.0), 1.0) : 0.0
        if (abs(estimatedProgress - clamped) > 0.005 || clamped == 0.0 || clamped == 1.0),
           estimatedProgress != clamped { estimatedProgress = clamped }
    }
}

@MainActor
public final class KoolearnSelectionState: ObservableObject {
    @Published public var activeSelectionClip: SelectionClipDraft?
    @Published public var pageHighlightCount: Int = 0
    @Published public var isPureModeEnabled: Bool
    init(isPureModeEnabled: Bool = true) { self.isPureModeEnabled = isPureModeEnabled }
    func updateActiveSelectionClip(_ value: SelectionClipDraft?) { if activeSelectionClip != value { activeSelectionClip = value } }
    func updatePageHighlightCount(_ value: Int) {
        let clamped = max(0, value)
        if pageHighlightCount != clamped { pageHighlightCount = clamped }
    }
    func updatePureMode(_ value: Bool) { if isPureModeEnabled != value { isPureModeEnabled = value } }
}

@MainActor
public final class KoolearnWebController: ObservableObject {
    public static let minZoom: Double = 0.8
    public static let maxZoom: Double = 1.5

    private enum DefaultsKey {
        static let pageZoom = "ielts.workbench.web.pageZoom"
        static let isPureModeEnabled = "ielts.workbench.web.isPureModeEnabled"
    }

    private enum ScriptMessageName {
        static let autoCapture = "ieltsWorkbenchAutoCapture"
        static let selection = "ieltsWorkbenchSelection"
        static let quickSaveSelection = "ieltsWorkbenchQuickSaveSelection"
        static let quickHighlight = "ieltsWorkbenchQuickHighlight"
        static let mediaDiscovered = "ieltsWorkbenchMediaDiscovered"
        static let loginState = "ieltsWorkbenchLoginState"
        static let practiceActivity = "ieltsWorkbenchPracticeActivity"
        static let allNames = [
            autoCapture, selection, quickSaveSelection, quickHighlight, mediaDiscovered, loginState, practiceActivity,
        ]
    }

    private enum ManagedTaskSlot: Hashable {
        case surfaceLeaveTrim, loginState, awaitingLoginReset, cookieRecheck
        case visibilityHide, processRecovery, captureBridgeLoad
    }

    nonisolated internal static let desktopSafariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.6 Safari/605.1.15"
    private nonisolated static let logger = ObsLog.logger(category: "KoolearnWebController")
    private static let processCrashBackoffMs: [Int] = [250, 1000, 2500]
    private static let explicitFingerprintRegex =
        try? NSRegularExpression(pattern: #""source_fingerprint"\s*:\s*("(?:[^"\\]|\\.)*")"#)
    private static let explicitAttemptGroupRegex =
        try? NSRegularExpression(pattern: #""attempt_group_id"\s*:\s*("(?:[^"\\]|\\.)*")"#)
    private static var cachedCaptureBridgeSource: String?
    private static var cachedLateCaptureBridgeScript: String?
    private static var cachedCaptureBridgeUserScript: WKUserScript?
    private static var didAttemptDiskCaptureBridgeLoad = false
    private static var captureBridgeDiskLoadTask: Task<String?, Never>?
    private static var captureBridgeLoadToken: UInt64 = 0
    private nonisolated static let captureBridgeDiskLoaderOverrideForTesting =
        OSAllocatedUnfairLock<(@Sendable () -> String?)?>(initialState: nil)
    private static var registeredGeistWebFontBase64: String?
    private static var cachedDiskGeistWebFontBase64: String?
    private static var cachedGeistWebFontScriptSource: String?
    private static var didAttemptDiskGeistFontLoad = false
    private static var geistDiskLoadTask: Task<String?, Never>?

    public let loadProgress = KoolearnLoadProgressState()
    public let selectionState: KoolearnSelectionState

    @Published public var canGoBack: Bool = false
    @Published public var canGoForward: Bool = false
    @Published public var currentURL: URL?
    @Published public var activeTab: KoolearnPracticeTab = .cambridge
    @Published public var isLoggedIn: Bool = false
    @Published public private(set) var hasResolvedLoginState: Bool = false
    @Published public private(set) var webProcessTerminatedNeedsManualReload: Bool = false
    @Published public private(set) var lastNavigationError: String? = nil

    public var shouldShowLoginButton: Bool { hasResolvedLoginState && !isLoggedIn }
    public var isAwaitingLogin: Bool { isAwaitingLoginCompletion }
    public var pendingNavigationURL: URL? { pendingURL }
    public var activeSelectionClip: SelectionClipDraft? {
        get { selectionState.activeSelectionClip }
        set { selectionState.updateActiveSelectionClip(newValue) }
    }

    public var isPracticeSurfaceVisible: Bool = true {
        didSet { if oldValue != isPracticeSurfaceVisible { updateEffectiveWebViewVisibility() } }
    }
    public var observabilityRecorder: ObservabilityRecorder? {
        didSet { KoolearnMediaDownloader.configureObservabilityRecorder(observabilityRecorder) }
    }
    public var onAutoCaptureDetectedWithContext: ((CaptureDraft, String, CaptureRunContext) -> Void)?
    public var onAutoCaptureFailed: ((AutoCaptureFailureEvent) -> Void)?
    public var onExplicitReload: (() -> Void)?
    public var onExplicitReloadRoute: ((_ url: URL?, _ routeKey: String) -> Void)?
    public var onQuickSaveSelection: ((SelectionClipDraft) -> Void)?
    public var onHighlightStatusChanged: ((String) -> Void)?
    public var onHighlightActionFailed: ((String) -> Void)?
    public var onPresentLocalDictionaryLookup: ((_ term: String, _ anchorRect: NSRect, _ positioningView: NSView) -> Void)?

    public static func canonicalRouteKey(for url: URL?) -> String { canonicalPrefetchRouteKey(for: url) }

    @Published public var pageZoom: Double {
        didSet {
            let clamped = Self.clampZoom(pageZoom)
        if abs(clamped - pageZoom) > 1e-6 { return pageZoom = clamped }
            userDefaults.set(clamped, forKey: DefaultsKey.pageZoom)
            webView?.pageZoom = CGFloat(clamped)
            activeSelectionClip = nil
        }
    }

    @Published public var isPureModeEnabled: Bool {
        didSet {
            if oldValue != isPureModeEnabled {
                recordPureModeToggleEvent(enabled: isPureModeEnabled)
            }
            syncPureModeSetting(isPureModeEnabled)
        }
    }

    private typealias ActiveAutoCaptureRunMeta = (
        generation: UInt64, runId: String, sourceUrl: String, fingerprint: String, payloadBytes: Int, triggerSource: String,
        attemptGroupID: String?, traceSpan: ObsActiveSpan?
    )

    public struct AutoCaptureWorkerThreadMetrics: Equatable, Sendable {
        public let encodedOffMainThread: Bool
        public let auditedOffMainThread: Bool
        public let usedPrecomputedIdentity: Bool
        public let usedPrecomputedAudit: Bool

        public init(
            encodedOffMainThread: Bool,
            auditedOffMainThread: Bool,
            usedPrecomputedIdentity: Bool,
            usedPrecomputedAudit: Bool
        ) {
            self.encodedOffMainThread = encodedOffMainThread
            self.auditedOffMainThread = auditedOffMainThread
            self.usedPrecomputedIdentity = usedPrecomputedIdentity
            self.usedPrecomputedAudit = usedPrecomputedAudit
        }
    }

    public struct PracticeActivityWorkerThreadMetrics: Equatable, Sendable {
        public let processedOffMainThread: Bool
        public let recordedEventCount: Int

        public init(processedOffMainThread: Bool, recordedEventCount: Int) {
            self.processedOffMainThread = processedOffMainThread
            self.recordedEventCount = recordedEventCount
        }
    }

    private enum CachedAutoCapturePayload {
        case data(Data)
        case utf8String(String)
        case dictionary([String: Any])

        var data: Data? {
            switch self {
            case .data(let d): return d
            case .utf8String(let s): return s.data(using: .utf8)
            case .dictionary(let dict):
                guard JSONSerialization.isValidJSONObject(dict) else { return nil }
                return try? JSONSerialization.data(withJSONObject: dict)
            }
        }
    }

    private struct SendableAutoCaptureDictionary: @unchecked Sendable {
        let value: [String: Any]
    }

    private enum AutoCaptureMessagePayload: Sendable {
        case jsonString(String)
        case dictionary(SendableAutoCaptureDictionary)
    }

    private struct SendablePracticeActivityDictionary: @unchecked Sendable {
        let value: [String: Any]
    }

    private enum PracticeActivityMessagePayload: Sendable {
        case jsonString(String)
        case dictionary(SendablePracticeActivityDictionary)

        nonisolated func decodeEnvelope() -> [String: Any]? {
            switch self {
            case .jsonString(let raw):
                return WebSharedJSON.decodeDict(from: raw)
            case .dictionary(let dict):
                return WebSharedJSON.decodeDict(from: dict.value)
            }
        }
    }

    private enum AutoCaptureWorkerResult: Sendable {
        case parsed(
            payloadData: Data,
            parseResult: CaptureParseResult,
            encodedOffMainThread: Bool,
            auditedOffMainThread: Bool
        )
        case encodeFailed(code: String, detail: String, raw: String?, encodedOffMainThread: Bool)
    }

    private struct PreparedAutoCaptureMessage {
        let payload: AutoCaptureMessagePayload
        let estimatedBytes: Int
        let fingerprint: String
        let attemptGroupID: String?
        let cachedForFailure: CachedAutoCapturePayload
    }

    private struct RecentAutoCaptureReceipt {
        let canonicalKey, canonicalCompositeKey, authoritativeKey, fingerprint, routeKey, sourceEntityId, contentDigest: String
        let seenDigests: Set<String>
        let richnessScore, richnessTier, partCount, questionCount: Int
        let partSet, questionNumbers: Set<Int>
        let isWriting, isSpeaking: Bool
        let recordedSpeakingCount: Int
        let speakingQuestionKeys: Set<String>

        func merged(with newer: RecentAutoCaptureReceipt) -> RecentAutoCaptureReceipt {
            let unionParts = partSet.union(newer.partSet)
            let unionQs = questionNumbers.union(newer.questionNumbers)
            let unionSpeakingKeys = speakingQuestionKeys.union(newer.speakingQuestionKeys)
            var unionDigests = seenDigests
            if !newer.contentDigest.isEmpty { unionDigests.insert(newer.contentDigest) }
            if unionDigests.count > 16 { unionDigests = [newer.contentDigest].filter { !$0.isEmpty }.reduce(into: Set<String>()) { $0.insert($1) } }
            return RecentAutoCaptureReceipt(
                canonicalKey: newer.canonicalKey,
                canonicalCompositeKey: newer.canonicalCompositeKey.isEmpty ? canonicalCompositeKey : newer.canonicalCompositeKey,
                authoritativeKey: newer.authoritativeKey.isEmpty ? authoritativeKey : newer.authoritativeKey,
                fingerprint: newer.fingerprint,
                routeKey: newer.routeKey.isEmpty ? routeKey : newer.routeKey,
                sourceEntityId: newer.sourceEntityId.isEmpty ? sourceEntityId : newer.sourceEntityId,
                contentDigest: newer.contentDigest,
                seenDigests: unionDigests,
                richnessScore: max(richnessScore, newer.richnessScore),
                richnessTier: max(richnessTier, newer.richnessTier),
                partCount: max(partCount, max(newer.partCount, unionParts.count)),
                questionCount: max(questionCount, max(newer.questionCount, unionQs.count)),
                partSet: unionParts,
                questionNumbers: unionQs,
                isWriting: newer.isWriting,
                isSpeaking: newer.isSpeaking,
                recordedSpeakingCount: max(recordedSpeakingCount, newer.recordedSpeakingCount),
                speakingQuestionKeys: unionSpeakingKeys
            )
        }
    }

    private let userDefaults: UserDefaults
    private var attachmentStore: AttachmentStore?, databaseManager: DatabaseManager?
    private var webView: KoolearnFocusWebView?, navigationBridge: WebViewNavigationDelegate?, cookieObserver: WeakCookieStoreObserver?
    private var observations: [NSKeyValueObservation] = []
    private var compiledRuleList: WKContentRuleList?, ruleListLoadTask: Task<WKContentRuleList?, Never>?
    private var managedTasks: [ManagedTaskSlot: (id: UUID, task: Task<Void, Never>)] = [:]
    private var loginAuthConfirmedValue: Bool?, lastInstalledPureMode: Bool?
    private var hasToggledPureModeInSession = false
    private var loginAuthConfirmedGeneration: UInt64 = 0, navigationGeneration: UInt64 = 0, injectedGeistFontGeneration: UInt64 = 0
    private var lastBridgeLoginMessageGeneration: UInt64 = 0, explicitLoadGeneration: UInt64 = 0, autoCaptureParseGeneration: UInt64 = 0
    private var isAwaitingLoginCompletion = false, isWindowVisible = true, didCommitCurrentNavigation = false
    private var didLastNavigationFail = false, needsLoginStateCheckWhenVisible = false
    private var lastSurfaceLeaveMemoryTrimUptime: TimeInterval = -1000
    private var lastSyncedPureMode: (gen: UInt64, url: URL?, enabled: Bool?) = (0, nil, nil)
    private var pendingURL: URL?, lastLoadedURL: URL?
    private var marketingRedirectTimestamps: [Date] = [], contentProcessCrashTimestamps: [Date] = []
    private var activeAutoCaptureParseTasks: [String: Task<Void, Never>] = [:]
    private var activeAutoCaptureParseMeta: [String: ActiveAutoCaptureRunMeta] = [:]
    private var pendingAutoCaptureEncodeTasks: [UUID: Task<Void, Never>] = [:]
    private var latestCommittedAutoCaptureGenerationByKey: [String: UInt64] = [:]
    private var didRecordCaptureBridgeMissingOnDisk = false
    private var recentAutoCaptureByCanonicalKey: [String: RecentAutoCaptureReceipt] = [:], recentAutoCaptureOrder: [String] = []
    private var lastAutoCapturePayloadForFailure: (routeKey: String, fingerprint: String, payload: CachedAutoCapturePayload)?
    public var onAutoCaptureWorkerMetricsForTesting: ((AutoCaptureWorkerThreadMetrics) -> Void)?
    public var onPracticeActivityBatchProcessedForTesting: (@Sendable (PracticeActivityWorkerThreadMetrics) -> Void)?
    private let practiceActivityQueue = DispatchQueue(
        label: "io.github.nanzhi84.IELTSWorkbench.practiceActivity",
        qos: .utility
    )
    public var jsEvaluatorForTesting: (@MainActor (String, WKWebView) -> (result: Any?, error: Error?))?
    private var lastAttemptGroupByRoute: (gen: UInt64, routeKey: String, groupID: String)?
    private var persistedFailureRawKeys: Set<String> = []
    private var lastRecordedNavHostPath = "", lastPrefetchRouteKey = ""
    private var activeProactivePrefetchTasks: [UUID: Task<Void, Never>] = [:]
    private let teardownBox = WebViewTeardownBox()

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.pageZoom = userDefaults.object(forKey: DefaultsKey.pageZoom) != nil
            ? Self.clampZoom(userDefaults.double(forKey: DefaultsKey.pageZoom)) : 1.0
        let env = ProcessInfo.processInfo.environment
        let pureEnv = env["IELTS_PURE_MODE"]?.webLowerTrimmed ?? ""
        let savedPure = userDefaults.object(forKey: DefaultsKey.isPureModeEnabled) as? Bool ?? true
        let resolvedPureMode = pureEnv.isEmpty ? savedPure : !["0", "false", "off"].contains(pureEnv)
        self.isPureModeEnabled = resolvedPureMode
        self.selectionState = KoolearnSelectionState(isPureModeEnabled: resolvedPureMode)
        if let tabEnv = env["IELTS_PRACTICE_TAB"]?.webLowerTrimmed,
           let tab = KoolearnPracticeTab(rawValue: tabEnv), tab != .cambridge {
            self.activeTab = tab
            self.pendingURL = tab.url
        }
        Self.startCaptureBridgeDiskLoadTaskIfNeeded()
    }

    deinit { teardownBox.cleanUpOnDealloc() }

    private func scheduleManagedTask(_ slot: ManagedTaskSlot, body: @escaping @MainActor () async -> Void) {
        cancelManagedTask(slot)
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.managedTasks[slot]?.id == id { self?.managedTasks.removeValue(forKey: slot) }
                self?.teardownBox.removeTask(id: id)
            }
            await body()
        }
        managedTasks[slot] = (id, task)
        teardownBox.insertTask(task, id: id)
    }

    private func cancelManagedTask(_ slot: ManagedTaskSlot) {
        guard let entry = managedTasks.removeValue(forKey: slot) else { return }
        entry.task.cancel()
        teardownBox.removeTask(id: entry.id)
    }

    private func evalJS(
        _ script: String, in webView: WKWebView, _ completion: @escaping @MainActor (KoolearnWebController, WKWebView, Any?, Error?) -> Void
    ) {
        if let testEval = jsEvaluatorForTesting {
            let outcome = testEval(script, webView)
            completion(self, webView, outcome.result, outcome.error)
            return
        }
        webView.evaluateJavaScript(script) { [weak self, weak webView] result, error in
            Self.performOnMain { [weak self, weak webView] in if let self, let webView { completion(self, webView, result, error) } }
        }
    }

    internal func applyDesiredZoom(to webView: WKWebView) {
        let desired = CGFloat(pageZoom)
        if abs(webView.pageZoom - desired) > 0.001 { webView.pageZoom = desired }
    }

    private func syncActiveTab(for url: URL) {
        let inferred = Self.inferredTab(for: url)
        if activeTab != inferred { activeTab = inferred }
    }

    private func clearLoginAuthConfirmation() { loginAuthConfirmedGeneration = 0; loginAuthConfirmedValue = nil }
    private func clearFailureCache() { lastAutoCapturePayloadForFailure = nil; persistedFailureRawKeys.removeAll() }
    private func clearRecentAutoCaptureCache() { recentAutoCaptureByCanonicalKey.removeAll(); recentAutoCaptureOrder.removeAll() }

    private func recordRecentAutoCaptureReceipt(_ receipt: RecentAutoCaptureReceipt) {
        if recentAutoCaptureByCanonicalKey[receipt.canonicalKey] == nil { recentAutoCaptureOrder.append(receipt.canonicalKey) }
        recentAutoCaptureByCanonicalKey[receipt.canonicalKey] = receipt
        while recentAutoCaptureByCanonicalKey.count > 128, !recentAutoCaptureOrder.isEmpty {
            recentAutoCaptureByCanonicalKey.removeValue(forKey: recentAutoCaptureOrder.removeFirst())
        }
    }

    private static func stripSpeakingLegacyDateSuffix(_ fingerprint: String) -> String {
        let trimmed = fingerprint.webTrimmed
        guard trimmed.lowercased().hasPrefix("koolearn:speaking:") else { return trimmed }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[4].count == 10 else { return trimmed }
        let b = Array(parts[4].utf8)
        let isDate = b[4] == 0x2D && b[7] == 0x2D
            && [0, 1, 2, 3, 5, 6, 8, 9].allSatisfy { (0x30...0x39).contains(b[$0]) }
        return isDate ? parts[0...3].joined(separator: ":") : trimmed
    }

    private static func preParseTaskKey(forExplicitFingerprint explicitFingerprint: String, generation: UInt64) -> String {
        let trimmed = explicitFingerprint.webTrimmed
        guard !trimmed.isEmpty else { return "__anonymous:\(generation)" }
        let cleaned = stripSpeakingLegacyDateSuffix(trimmed)
        let normFp = CaptureCanonicalIdentity.normalizeFingerprint(cleaned)
        if let alias = CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: normFp) {
            if alias.hasPrefix("writing:") {
                let parts = normFp.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                if parts.count > 4 {
                    let tail = parts[4...]
                    let hasMock = tail.contains("mock")
                    var qQual = ""
                    if let qIdx = tail.firstIndex(of: "q"), qIdx + 1 < parts.endIndex {
                        qQual = "q:\(parts[qIdx + 1])"
                    }
                    if hasMock && !qQual.isEmpty { return "\(alias)|mock:\(qQual)" }
                    if hasMock { return "\(alias)|mock" }
                    if !qQual.isEmpty { return "\(alias)|\(qQual)" }
                }
            }
            return alias
        }
        return normFp
    }

    private static func canonicalDedupKey(for identity: CaptureCanonicalIdentity, draft: CaptureDraft) -> String {
        if let authKey = identity.authoritativeRecordKey, !authKey.isEmpty {
            if case .writing = draft {
                return identity.canonicalUnitKey.isEmpty ? authKey : "\(authKey)|\(identity.canonicalUnitKey)"
            }
            return authKey
        }
        if !identity.canonicalCompositeKey.isEmpty { return identity.canonicalCompositeKey }
        if !identity.canonicalFingerprint.isEmpty { return identity.canonicalFingerprint }
        return ""
    }

    private func invalidateRecentAutoCapture(forFingerprint fingerprint: String) {
        let cleaned = Self.stripSpeakingLegacyDateSuffix(fingerprint)
        let normFp = CaptureCanonicalIdentity.normalizeFingerprint(cleaned)
        let alias = CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: normFp)
        let preKey = Self.preParseTaskKey(forExplicitFingerprint: fingerprint, generation: 0)
        let toRemove = Set(recentAutoCaptureByCanonicalKey.compactMap { key, val -> String? in
            let valCleaned = Self.stripSpeakingLegacyDateSuffix(val.fingerprint)
            let valNorm = CaptureCanonicalIdentity.normalizeFingerprint(valCleaned)
            if key == alias || key == normFp || key == preKey || val.fingerprint == fingerprint || valNorm == normFp
                || (!val.canonicalCompositeKey.isEmpty && (val.canonicalCompositeKey == fingerprint || val.canonicalCompositeKey == preKey))
                || (alias != nil && (val.authoritativeKey == alias || key.hasPrefix("\(alias!)|") || CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: valNorm) == alias))
            { return key }
            return nil
        })
        guard !toRemove.isEmpty else { return }
        toRemove.forEach { recentAutoCaptureByCanonicalKey.removeValue(forKey: $0) }
        recentAutoCaptureOrder.removeAll { toRemove.contains($0) }
    }

    public func invalidateRecentAutoCapture(forCanonicalKey canonicalKey: String) {
        let trimmed = canonicalKey.webTrimmed
        guard !trimmed.isEmpty else { return }
        let toRemove = Set(recentAutoCaptureByCanonicalKey.compactMap { key, val -> String? in
            (key == trimmed || val.canonicalCompositeKey == trimmed || val.authoritativeKey == trimmed) ? key : nil
        })
        guard !toRemove.isEmpty else { return }
        toRemove.forEach { recentAutoCaptureByCanonicalKey.removeValue(forKey: $0) }
        recentAutoCaptureOrder.removeAll { toRemove.contains($0) }
    }

    private func invalidateRecentAutoCapture(forRouteURL url: URL?) {
        guard let url else {
            clearRecentAutoCaptureCache()
            return
        }
        let routeKey = Self.canonicalPrefetchRouteKey(for: url)
        let urlAuthId = CaptureCanonicalIdentity.authoritativeIdFromURL(url.absoluteString)
        let toRemove = Set(recentAutoCaptureByCanonicalKey.compactMap { key, val -> String? in
            if val.routeKey.isEmpty || (!routeKey.isEmpty && val.routeKey == routeKey) { return key }
            if let urlAuthId, !urlAuthId.isEmpty {
                let needle = ":rec:\(urlAuthId)"
                if val.authoritativeKey.contains(needle) || key.contains(needle) { return key }
            }
            return nil
        })
        guard !toRemove.isEmpty else { return }
        toRemove.forEach { recentAutoCaptureByCanonicalKey.removeValue(forKey: $0) }
        recentAutoCaptureOrder.removeAll { toRemove.contains($0) }
    }

    private func resetNavigationState(reason: String, resetLoginAuth: Bool = false, clearFailureState: Bool = true) {
        activeSelectionClip = nil; didCommitCurrentNavigation = false; navigationGeneration &+= 1
        injectedGeistFontGeneration = 0; lastBridgeLoginMessageGeneration = 0
        if resetLoginAuth { clearLoginAuthConfirmation() }
        if clearFailureState { clearFailureCache() }
        cancelAllAutoCaptureParseTasks(notifyIncomplete: false, reason: reason)
    }

    private func ensureAndAttachPureModeRuleListIfNeeded(to webView: WKWebView) async {
        guard isPureModeEnabled else { return }
        var ruleList = compiledRuleList
        if ruleList == nil { ruleList = await ensureCompiledRuleList() }
        guard !Task.isCancelled, let ruleList, isPureModeEnabled else { return }
        webView.configuration.userContentController.add(ruleList)
    }

    private func attachPureModeRuleListIfNeeded(to webView: WKWebView) {
        guard isPureModeEnabled else { return }
        if let ruleList = compiledRuleList { return webView.configuration.userContentController.add(ruleList) }
        Task { @MainActor [weak self, weak webView] in
            if let self, let webView { await self.ensureAndAttachPureModeRuleListIfNeeded(to: webView) }
        }
    }

    private var isBridgeLoginSettledForCurrentNav: Bool {
        (loginAuthConfirmedGeneration == navigationGeneration && loginAuthConfirmedValue != nil)
            || (lastBridgeLoginMessageGeneration == navigationGeneration && hasResolvedLoginState)
    }

    public func selectTab(_ tab: KoolearnPracticeTab) {
        if activeTab != tab { activeTab = tab }
        activeSelectionClip = nil
        recordPracticeNavEvent(action: "select_tab", url: tab.url, tab: tab)
        load(url: tab.url)
    }

    public func openCambridgePractice(skill: Skill) {
        let targetURL = KoolearnPracticeTab.cambridgeURL(for: skill)
        if activeTab != .cambridge { activeTab = .cambridge }
        activeSelectionClip = nil
        recordPracticeNavEvent(action: "open_cambridge_skill", url: targetURL, tab: .cambridge)
        if let webView,
           !webProcessTerminatedNeedsManualReload,
           !didLastNavigationFail,
           let current = webView.url,
           Self.sameNormalizedPath(current, targetURL)
        {
            return
        }
        load(url: targetURL)
    }

    private func navigateHistory(action: String, forward: Bool) {
        activeSelectionClip = nil
        recordPracticeNavEvent(action: action, url: currentURL, tab: activeTab)
        if forward { webView?.goForward() } else { webView?.goBack() }
    }

    public func goBack() { navigateHistory(action: "go_back", forward: false) }
    public func goForward() { navigateHistory(action: "go_forward", forward: true) }

    public func reload() {
        let reloadURL = webView?.url ?? currentURL
        let reloadRouteKey = Self.canonicalPrefetchRouteKey(for: reloadURL)
        webProcessTerminatedNeedsManualReload = false
        didLastNavigationFail = false
        lastNavigationError = nil
        invalidateRecentAutoCapture(forRouteURL: reloadURL)
        resetNavigationState(reason: "reload")
        recordPracticeNavEvent(action: "reload", url: reloadURL, tab: activeTab)
        onExplicitReload?()
        onExplicitReloadRoute?(reloadURL, reloadRouteKey)
        if let webView, webView.url != nil { webView.reload() } else {
            load(url: pendingURL ?? activeTab.url)
        }
    }

    private func prepareWebViewForRecovery(_ webView: WKWebView) {
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        webView.pageZoom = CGFloat(pageZoom)
        lastInstalledPureMode = nil
        hasToggledPureModeInSession = false
        installUserScripts(on: webView.configuration.userContentController, pureModeEnabled: isPureModeEnabled)
    }

    private func recoveryTargetURL(for webView: WKWebView?) -> URL {
        webView?.url ?? lastLoadedURL ?? currentURL ?? pendingURL ?? activeTab.url
    }

    public func recoverFromWebProcessTermination() {
        cancelManagedTask(.processRecovery)
        contentProcessCrashTimestamps.removeAll()
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        didLastNavigationFail = false
        lastNavigationError = nil
        resetNavigationState(reason: "web_process_manual_recovery", resetLoginAuth: true)
        observabilityRecorder?.recordErrorAndRecovery(
            category: .network, source: "KoolearnWebController", code: "web_process_manual_recovery",
            message: "Manual recovery triggered after web process termination", recovery: .reloadWeb,
            extra: ["has_webview": webView != nil ? "true" : "false"]
        )
        guard let webView else { return load(url: recoveryTargetURL(for: nil)) }
        prepareWebViewForRecovery(webView)
        attachPureModeRuleListIfNeeded(to: webView)
        webView.load(URLRequest(url: recoveryTargetURL(for: webView)))
    }

    private func setZoom(_ target: Double) {
        let next = Self.clampZoom(target)
        if abs(next - pageZoom) > 1e-6 { pageZoom = next }
    }
    private func applyZoomAction(_ target: Double, controlId: String, trigger: String, keyCombo: String? = nil) {
        let fromZoom = pageZoom
        setZoom(target)
        let toZoom = pageZoom
        var meta: [String: String] = [
            "from_zoom": String(format: "%.2f", fromZoom),
            "to_zoom": String(format: "%.2f", toZoom),
            "changed": abs(toZoom - fromZoom) > 1e-6 ? "true" : "false",
            "trigger": trigger,
        ]
        if let keyCombo, !keyCombo.isEmpty { meta["key_combo"] = keyCombo }
        observabilityRecorder?.recordClick(
            controlId: controlId,
            surface: "practice.web",
            source: "native",
            eventType: trigger == "shortcut" ? .hotkeyAction : .uiClick,
            entityType: "practice_zoom",
            entityId: controlId,
            meta: meta
        )
    }
    public func performZoomIn(trigger: String, keyCombo: String? = nil) {
        applyZoomAction(pageZoom + 0.1, controlId: "zoom_in", trigger: trigger, keyCombo: keyCombo)
    }
    public func performZoomOut(trigger: String, keyCombo: String? = nil) {
        applyZoomAction(pageZoom - 0.1, controlId: "zoom_out", trigger: trigger, keyCombo: keyCombo)
    }
    public func performResetZoom(trigger: String, keyCombo: String? = nil) {
        applyZoomAction(1.0, controlId: "zoom_reset", trigger: trigger, keyCombo: keyCombo)
    }

    private func syncPureModeSetting(_ enabled: Bool) {
        selectionState.updatePureMode(enabled)
        userDefaults.set(enabled, forKey: DefaultsKey.isPureModeEnabled)
        applyPureModeToWebView(enabled)
    }

    public func setPureMode(_ enabled: Bool) {
        if isPureModeEnabled != enabled { isPureModeEnabled = enabled } else { syncPureModeSetting(enabled) }
    }

    public func setWindowVisibility(isVisible: Bool) {
        guard isWindowVisible != isVisible else { return }
        isWindowVisible = isVisible
        updateEffectiveWebViewVisibility()
    }

    private static func makeCachePruneScript(pruneBridgeCaches: Bool) -> String {
        let bridgeCacheBlock: String
        if pruneBridgeCaches {
            bridgeCacheBlock = """
              const out = {};
              try {
                const b = window.__ieltsWorkbenchBridge;
                if (typeof b?.getCacheStats === "function") out.cache_before = b.getCacheStats();
                if (typeof b?.pruneMemoryCaches === "function") out.cache_after = b.pruneMemoryCaches();
              } catch (err) { recordPruneErr("bridge", err); }
            """
        } else {
            bridgeCacheBlock = """
              const out = { skipped_bridge_cache_prune: true };
              try {
                const b = window.__ieltsWorkbenchBridge;
                if (typeof b?.getCacheStats === "function") {
                  const stats = b.getCacheStats();
                  out.cache_before = stats;
                  out.cache_after = stats;
                }
              } catch (err) { recordPruneErr("bridge", err); }
            """
        }
        return """
        (() => {
          const pruneErrors = [];
          const wsRe = new RegExp("[" + String.fromCharCode(9, 10, 11, 12, 13, 32) + "]+", "g");
          const recordPruneErr = (stage, err) => {
            if (pruneErrors.length >= 6) return;
            const raw = err && typeof err === "object" && err.message ? String(err.message) : String(err || "");
            const clean = raw.replace(wsRe, " ").trim();
            const entry = clean ? `${stage}:${clean}` : String(stage || "unknown");
            pruneErrors.push(entry.slice(0, 120));
          };
        \(bridgeCacheBlock)
          try {
            window.__ieltsWorkbenchPrunePurifierCaches?.();
            const p = typeof window.__ieltsWorkbenchGetPurifierStats === "function" ? window.__ieltsWorkbenchGetPurifierStats() : window.__ieltsWbPurifierStats;
            if (p && typeof p === "object") out.purifier = {
              totalRuns: Number(p.totalRuns || 0), fullScans: Number(p.fullScans || 0), incrementalScans: Number(p.incrementalScans || 0),
              observerCallbacks: Number(p.observerCallbacks || 0), totalRunMs: Math.round(Number(p.totalRunMs || 0) * 100) / 100,
              pausedSwipersCount: Number(p.pausedSwipersCount || 0),
              clutterMarked: Number(p.clutterMarked || 0), aiCorrectMarked: Number(p.aiCorrectMarked || 0),
              modalsHidden: Number(p.modalsHidden || 0), tabsAutoSwitched: Number(p.tabsAutoSwitched || 0),
              errors: Number(p.errors || 0), lastError: String(p.lastError || "").slice(0, 120)
            };
          } catch (err) { recordPruneErr("purifier", err); }
          try { if (typeof window.__ieltsWorkbenchDomObserver?.getStats === "function") out.dom_observer = window.__ieltsWorkbenchDomObserver.getStats(); } catch (err) { recordPruneErr("dom_observer", err); }
          if (pruneErrors.length) out.prune_errors = pruneErrors;
          return JSON.stringify(out);
        })();
        """
    }

    private static let pruneTransientJSCachesScript = makeCachePruneScript(pruneBridgeCaches: true)
    private static let prunePurifierOnlyCachesScript = makeCachePruneScript(pruneBridgeCaches: false)

    private static func isMockOrMultiPartPracticeURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        let path = url.path.lowercased()
        if path.contains("/mock") || path.contains("/newmock") || path.contains("/paper") || path.contains("/analysis/") {
            return true
        }
        if path.contains("/speak"), let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let typeVal = comps.queryItems?.first(where: { $0.name.caseInsensitiveCompare("type") == .orderedSame })?.value,
           typeVal.webLowerTrimmed == "part23"
        {
            return true
        }
        return false
    }

    public static func surfaceLeaveTelemetryTrigger(for url: URL?, hasActiveAutoCaptureParseTasks: Bool = false) -> String {
        let preserveMockBridgeCaches = isMockOrMultiPartPracticeURL(url) || hasActiveAutoCaptureParseTasks
        return preserveMockBridgeCaches ? "surface_leave_mock_preserved" : "surface_leave"
    }

    public func handleMemoryPressure() {
        cancelSurfaceLeaveMemoryTrim()
        lastAutoCapturePayloadForFailure = nil
        clearRecentAutoCaptureCache()
        Self.cachedGeistWebFontScriptSource = nil
        KoolearnMediaDownloader.clearResolvedURLCache()
        if let webView {
            let activeURL = webView.url ?? currentURL
            evalJS(Self.pruneTransientJSCachesScript, in: webView) { this, _, result, error in
                this.recordWebRuntimeTelemetry(trigger: "memory_pressure", rawResult: result, error: error, url: activeURL)
            }
        }
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
    }

    public func trimTransientMemoryOnLeave() {
        cancelSurfaceLeaveMemoryTrim()
        guard !isPracticeSurfaceVisible, webView != nil else { return }
        flushPracticeActivityInWebView()
        scheduleManagedTask(.surfaceLeaveTrim) { [weak self] in
            try? await Task.sleep(for: .milliseconds(350), clock: .suspending)
            guard !Task.isCancelled, let self, !self.isPracticeSurfaceVisible,
                  let webView = self.webView, !webView.isLoading else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastSurfaceLeaveMemoryTrimUptime) >= 15.0 else { return }
            self.lastSurfaceLeaveMemoryTrimUptime = now
            let activeURL = webView.url ?? self.currentURL
            let hasActiveAutoCapture = !self.activeAutoCaptureParseTasks.isEmpty
                || !self.pendingAutoCaptureEncodeTasks.isEmpty
            let preserveMockBridgeCaches = Self.isMockOrMultiPartPracticeURL(activeURL)
                || hasActiveAutoCapture
            let trigger = Self.surfaceLeaveTelemetryTrigger(
                for: activeURL, hasActiveAutoCaptureParseTasks: hasActiveAutoCapture
            )
            if !preserveMockBridgeCaches { KoolearnMediaDownloader.clearResolvedURLCache() }
            let script = preserveMockBridgeCaches ? Self.prunePurifierOnlyCachesScript : Self.pruneTransientJSCachesScript
            do {
                let rawStats = try await webView.evaluateJavaScript(script)
                self.recordWebRuntimeTelemetry(trigger: trigger, rawResult: rawStats, error: nil, url: activeURL)
            } catch {
                self.recordWebRuntimeTelemetry(trigger: trigger, rawResult: nil, error: error, url: activeURL)
            }
            guard !Task.isCancelled, !self.isPracticeSurfaceVisible, !preserveMockBridgeCaches else { return }
            await WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
        }
    }

    private func cancelSurfaceLeaveMemoryTrim() { cancelManagedTask(.surfaceLeaveTrim) }
    private var isEffectiveWebViewVisible: Bool { isPracticeSurfaceVisible && isWindowVisible }

    private func clearAwaitingLoginCompletion() {
        isAwaitingLoginCompletion = false
        cancelManagedTask(.awaitingLoginReset)
        cancelManagedTask(.cookieRecheck)
    }

    private func beginAwaitingLoginCompletion() {
        clearAwaitingLoginCompletion()
        isAwaitingLoginCompletion = true
        if loginAuthConfirmedValue == false {
            clearLoginAuthConfirmation()
        }
        scheduleManagedTask(.awaitingLoginReset) { [weak self] in
            try? await Task.sleep(for: .seconds(120), clock: .suspending)
            guard !Task.isCancelled, let self else { return }
            self.isAwaitingLoginCompletion = false
            self.cancelManagedTask(.cookieRecheck)
        }
    }

    private func updateEffectiveWebViewVisibility() {
        cancelManagedTask(.visibilityHide)
        if isEffectiveWebViewVisible {
            cancelSurfaceLeaveMemoryTrim()
            guard let wv = webView else { return }
            if wv.isHidden { wv.isHidden = false }
            applyDesiredZoom(to: wv)
            if needsLoginStateCheckWhenVisible && !wv.isLoading {
                needsLoginStateCheckWhenVisible = false
                if !isBridgeLoginSettledForCurrentNav { scheduleLoginStateChecks(in: wv) }
            }
            return
        }
        if managedTasks[.loginState] != nil || !hasResolvedLoginState { needsLoginStateCheckWhenVisible = true }
        cancelManagedTask(.loginState)
        cancelManagedTask(.cookieRecheck)
        guard let wv = webView else { return }
        flushPracticeActivityInWebView()
        wv.pauseAllMediaPlayback(completionHandler: nil)
        guard !wv.isHidden else { return }
        if !isWindowVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return wv.isHidden = true }
        scheduleManagedTask(.visibilityHide) { [weak self, weak wv] in
            try? await Task.sleep(for: .milliseconds(160), clock: .suspending)
            if !Task.isCancelled, let self, let wv, !self.isEffectiveWebViewVisible { wv.isHidden = true }
        }
    }

    public func configureGeistWebFont(base64: String?) {
        let trimmed = base64?.webTrimmed
        let previous = Self.resolvedGeistBase64WithoutDiskLoad
        if let trimmed, !trimmed.isEmpty, Self.registeredGeistWebFontBase64 != trimmed {
            let matchesDisk = Self.didAttemptDiskGeistFontLoad && (Self.cachedDiskGeistWebFontBase64 == trimmed)
            Self.registeredGeistWebFontBase64 = trimmed
            if !matchesDisk { Self.cachedGeistWebFontScriptSource = nil }
        }
        guard let webView else { return }
        let didChange = (trimmed?.isEmpty == false && previous != trimmed)
        if didChange || injectedGeistFontGeneration != navigationGeneration { injectGeistWebFontIfNeeded(in: webView, force: didChange) }
    }

    private func injectGeistWebFontIfNeeded(in webView: WKWebView, force: Bool = false) {
        guard let url = webView.url, Self.isAllowedPracticeURL(url) else { return }
        let targetGen = navigationGeneration
        if !force && injectedGeistFontGeneration == targetGen { return }
        if let source = Self.geistWebFontInjectionSourceIfReady() {
            injectedGeistFontGeneration = targetGen
            return evalJS(source, in: webView) { this, _, _, error in
                if error != nil, this.injectedGeistFontGeneration == targetGen { this.injectedGeistFontGeneration = 0 }
            }
        }
        guard !Self.didAttemptDiskGeistFontLoad else { return }
        let loadTask = Self.geistDiskLoadTask ?? {
            let t = Task.detached(priority: .utility) { Self.loadGeistVariableFontBase64FromDisk() }
            Self.geistDiskLoadTask = t
            return t
        }()
        Task { @MainActor [weak self, weak webView] in
            let loaded = await loadTask.value
            Self.geistDiskLoadTask = nil
            if !Self.didAttemptDiskGeistFontLoad {
                Self.didAttemptDiskGeistFontLoad = true
                Self.cachedDiskGeistWebFontBase64 = loaded
            }
            guard let self, let webView, self.navigationGeneration == targetGen,
                  let activeURL = webView.url, Self.isAllowedPracticeURL(activeURL),
                  let source = Self.geistWebFontInjectionSourceIfReady(),
                  force || self.injectedGeistFontGeneration != targetGen else { return }
            self.injectedGeistFontGeneration = targetGen
            do { _ = try await webView.evaluateJavaScript(source) } catch {
                if self.injectedGeistFontGeneration == targetGen { self.injectedGeistFontGeneration = 0 }
            }
        }
    }

    public func configureAttachmentStore(_ store: AttachmentStore) { attachmentStore = store }
    public func configureDatabaseManager(_ databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
        if attachmentStore == nil {
            attachmentStore = databaseManager.attachmentStore
        }
    }

    private func resolvedAttachmentStore() -> AttachmentStore {
        if let attachmentStore { return attachmentStore }
        if let databaseManager {
            attachmentStore = databaseManager.attachmentStore
            return databaseManager.attachmentStore
        }
        let fallback = AttachmentStore()
        attachmentStore = fallback
        return fallback
    }

    private static func bridgeInvokeJS(
        _ method: String, args: [String] = [], returnExpr: String? = nil, missingReturn: String? = nil
    ) -> String {
        let call = "window.__ieltsWorkbenchBridge.\(method)(\(args.joined(separator: ", ")))"
        let cond = "window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.\(method) === \"function\""
        return returnExpr.map { "(() => { if (!(\(cond))) return \(missingReturn ?? "null"); const r = \(call); return \($0); })();" }
            ?? "(() => { if (\(cond)) { \(call); } })();"
    }

    public func notifyAutoCaptureResult(fingerprint: String, status: String) {
        let trimmedFp = fingerprint.webTrimmed
        guard !trimmedFp.isEmpty else { return }
        let normStatus = status.webTrimmed
        let lowerStatus = normStatus.lowercased()
        if lowerStatus == "incomplete" {
            invalidateRecentAutoCapture(forFingerprint: trimmedFp)
        } else if lowerStatus == "accepted", let cached = lastAutoCapturePayloadForFailure {
            let routeKey = Self.canonicalPrefetchRouteKey(for: currentURL)
            if cached.fingerprint == trimmedFp || cached.fingerprint.isEmpty
                || (!routeKey.isEmpty && cached.routeKey == routeKey) { lastAutoCapturePayloadForFailure = nil }
        }
        guard let webView else { return }
        let script = Self.bridgeInvokeJS(
            "notifyAutoCaptureResult", args: [WebSharedJSON.jsStringLiteral(trimmedFp), WebSharedJSON.jsStringLiteral(normStatus)],
            returnExpr: #""ok""#, missingReturn: #""bridge_missing""#
        )
        let activeURL = webView.url ?? currentURL
        evalJS(script, in: webView) { this, _, result, error in
            if let error {
                let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
                Self.logger.warning("notifyAutoCaptureResult eval failed (status=\(normStatus, privacy: .public)): \(desc, privacy: .public)")
                this.recordWebHealthEvent(entityType: "bridge_ipc", entityId: "notify_auto_capture_result_failed", url: activeURL,
                                          meta: ["event": "notify_auto_capture_result_failed", "status": normStatus, "error_detail": desc])
            } else if (result as? String) == "bridge_missing" {
                Self.logger.warning("notifyAutoCaptureResult skipped because capture bridge is missing (status=\(normStatus, privacy: .public))")
                this.recordWebHealthEvent(entityType: "bridge_ipc", entityId: "notify_auto_capture_result_bridge_missing", url: activeURL,
                                          meta: ["event": "notify_auto_capture_result_bridge_missing", "status": normStatus])
            }
        }
    }

    public func retryAutoCapture() {
        clearRecentAutoCaptureCache()
        let hp = Self.hostPath(for: webView?.url ?? currentURL)
        let extra: [String: String]? = hp.combined.isEmpty ? nil : ["host_path": hp.combined]
        guard let webView else {
            observabilityRecorder?.recordErrorAndRecovery(
                category: .capture, source: "KoolearnWebController", code: "auto_capture_retry_no_webview",
                message: "Auto-capture retry requested without active web view", recovery: .retry, extra: extra
            )
            return
        }
        let script = """
        (() => {
          if (typeof window.__ieltsWorkbenchBridge?.retryAutoCapture === "function") {
            window.__ieltsWorkbenchBridge.retryAutoCapture(); return "retried";
          }
          return "unavailable";
        })();
        """
        evalJS(script, in: webView) { this, wv, result, error in
            if error == nil && (result as? String) == "retried" {
                this.observabilityRecorder?.recordErrorAndRecovery(
                    category: .capture, source: "KoolearnWebController", code: "auto_capture_retry",
                    message: "Auto-capture retry dispatched via capture bridge", recovery: .retry, extra: extra
                )
                return
            }
            this.observabilityRecorder?.recordErrorAndRecovery(
                category: .capture, source: "KoolearnWebController", code: "auto_capture_retry_reload",
                message: "Capture bridge unavailable during retry; reloading web view", recovery: .reloadWeb, extra: extra
            )
            this.cancelAllAutoCaptureParseTasks(notifyIncomplete: false, reason: "fingerprint_reset")
            wv.evaluateJavaScript(Self.bridgeInvokeJS("resetFingerprint", args: ["undefined"]), completionHandler: nil)
            this.reload()
        }
    }

    public func tearDown() {
        for slot in Array(managedTasks.keys) { cancelManagedTask(slot) }
        isAwaitingLoginCompletion = false
        ruleListLoadTask?.cancel()
        ruleListLoadTask = nil
        cancelAllAutoCaptureParseTasks(notifyIncomplete: false, reason: "teardown")
        cancelProactivePrefetchTasks()
        clearFailureCache()
        clearRecentAutoCaptureCache()
        lastInstalledPureMode = nil
        hasToggledPureModeInSession = false
        lastNavigationError = nil
        activeSelectionClip = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        if let wv = webView {
            flushPracticeActivityInWebView()
            wv.pauseAllMediaPlayback(completionHandler: nil)
            wv.stopLoading()
            WebViewTeardownBox.detachHandlers(from: wv, messageNames: ScriptMessageName.allNames, cookieObserver: cookieObserver)
            wv.controller = nil
        }
        webView = nil
        navigationBridge = nil
        cookieObserver = nil
        onAutoCaptureDetectedWithContext = nil
        onAutoCaptureFailed = nil
        onExplicitReload = nil
        onExplicitReloadRoute = nil
        onQuickSaveSelection = nil
        onHighlightStatusChanged = nil
        onHighlightActionFailed = nil
        onPresentLocalDictionaryLookup = nil
        teardownBox.clearAndCancelTasks()
    }

    public func lookUpInSystemDictionary(_ draft: SelectionClipDraft) {
        guard let webView else { return }
        let text = LocalDictionaryFormatter.normalizeQuery(draft.selectedText)
        guard !text.isEmpty else { return }
        let rect = webViewAnchorRect(
            topDownX: draft.anchorX, topDownY: draft.anchorY,
            width: draft.anchorWidth, height: draft.anchorHeight, in: webView
        )
        presentLocalDictionaryLookup(term: text, anchorRect: rect)
    }

    fileprivate func presentLocalDictionaryLookup(term: String, anchorRect: NSRect) {
        guard let webView else { return }
        let cleaned = LocalDictionaryFormatter.normalizeQuery(term)
        guard !cleaned.isEmpty else { return }
        if let presenter = onPresentLocalDictionaryLookup { presenter(cleaned, anchorRect, webView) }
        else if let dictURL = LocalDictionaryFormatter.dictionaryAppURL(for: cleaned) { NSWorkspace.shared.open(dictURL) }
    }

    fileprivate func triggerLocalDictionaryLookupFromContextMenu(clickPoint: NSPoint, fallbackTerm: String?) {
        guard let webView else { return }
        let normalizedFallback = fallbackTerm
            .map(LocalDictionaryFormatter.normalizeQuery).flatMap { $0.isEmpty ? nil : $0 }
        if let draft = activeSelectionClip {
            let normDraft = LocalDictionaryFormatter.normalizeQuery(draft.selectedText)
            if !normDraft.isEmpty,
               normalizedFallback.map({ $0.caseInsensitiveCompare(normDraft) == .orderedSame }) ?? true {
                return lookUpInSystemDictionary(draft)
            }
        }
        let fallbackClickRect = clampedWebViewRect(
            NSRect(x: clickPoint.x, y: clickPoint.y, width: 1, height: 18), in: webView
        )
        let script = """
        (() => { try {
          const sel = window.getSelection && window.getSelection(); if (!sel || !sel.rangeCount) return null;
          const text = String(sel.toString() || "").trim(); if (!text) return null;
          const r = sel.getRangeAt(0).getBoundingClientRect(), ok = Number.isFinite(r.left) && Number.isFinite(r.top) && (r.width > 0 || r.height > 0);
          return JSON.stringify({ text, x: ok ? r.left : null, y: ok ? r.top : null, w: ok && Number.isFinite(r.width) ? r.width : null, h: ok && Number.isFinite(r.height) ? r.height : null });
        } catch (_) { return null; } })();
        """
        evalJS(script, in: webView) { this, webView, result, _ in
            if let obj = result.flatMap(WebSharedJSON.decodeDict(from:)), let domRaw = obj["text"] as? String {
                let domTerm = LocalDictionaryFormatter.normalizeQuery(domRaw)
                let cleanPrefix = normalizedFallback?.trimmingCharacters(in: CharacterSet(charactersIn: "….")).webLowerTrimmed ?? ""
                if !domTerm.isEmpty && (cleanPrefix.isEmpty || domTerm.lowercased().hasPrefix(cleanPrefix)) {
                    let anchorRect: NSRect
                    if let cssX = WebSharedJSON.doubleValue(obj["x"]), let cssY = WebSharedJSON.doubleValue(obj["y"]) {
                        let zoom = Double(webView.pageZoom)
                        let cssW = max(0, WebSharedJSON.doubleValue(obj["w"]) ?? 1)
                        let cssH = max(0, WebSharedJSON.doubleValue(obj["h"]) ?? 18)
                        anchorRect = this.webViewAnchorRect(
                            topDownX: cssX * zoom, topDownY: cssY * zoom, width: cssW * zoom, height: cssH * zoom, in: webView
                        )
                    } else { anchorRect = fallbackClickRect }
                    this.presentLocalDictionaryLookup(term: domTerm, anchorRect: anchorRect)
                    return
                }
            }
            if let fallback = normalizedFallback { this.presentLocalDictionaryLookup(term: fallback, anchorRect: fallbackClickRect) }
        }
    }

    private static func finiteClamped(_ value: CGFloat, fallback: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value.isFinite ? value : fallback, low), Swift.max(low, high))
    }

    private func webViewAnchorRect(topDownX: Double, topDownY: Double, width: Double, height: Double, in webView: WKWebView) -> NSRect {
        let b = webView.bounds
        let h = Self.finiteClamped(height > 0 ? CGFloat(height) : .nan, fallback: 18, min: 1, max: b.height)
        let topY = Self.finiteClamped(CGFloat(topDownY), fallback: 16, min: 0, max: b.height - h)
        let y = webView.isFlipped ? topY : max(0, b.height - topY - h)
        let x = topDownX.isFinite ? CGFloat(topDownX) : 16
        let w = (width.isFinite && width > 0) ? CGFloat(width) : 1
        return clampedWebViewRect(NSRect(x: x, y: y, width: w, height: h), in: webView)
    }

    private func clampedWebViewRect(_ raw: NSRect, in webView: WKWebView) -> NSRect {
        let b = webView.bounds
        guard b.width > 0, b.height > 0 else { return NSRect(x: 0, y: 0, width: 1, height: 1) }
        let x = Self.finiteClamped(raw.origin.x, fallback: b.midX, min: 4, max: b.width - 4)
        let h = Self.finiteClamped(raw.size.height > 0 ? raw.size.height : .nan, fallback: 18, min: 1, max: b.height)
        let y = Self.finiteClamped(raw.origin.y, fallback: b.midY, min: 0, max: b.height - h)
        let w = Self.finiteClamped(raw.size.width > 0 ? raw.size.width : .nan, fallback: 1, min: 1, max: b.width - x)
        return NSRect(x: x, y: y, width: w, height: h)
    }

    public func clearWebSelection() {
        activeSelectionClip = nil
        let js = """
        (() => { try { const s = window.getSelection && window.getSelection(); if (s && s.removeAllRanges) s.removeAllRanges(); } catch (_) {} })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    public func flushPracticeActivityInWebView() {
        guard let webView else { return }
        webView.evaluateJavaScript(Self.bridgeInvokeJS("flushPracticeActivity"), completionHandler: nil)
    }

    public func highlightCurrentSelection(fallbackDraft: SelectionClipDraft? = nil) {
        invokeHighlight("highlightCurrentSelection", fallback: fallbackDraft ?? activeSelectionClip, action: "add", trigger: "selection_popover")
    }
    public func removeHighlightsInCurrentSelection(fallbackDraft: SelectionClipDraft? = nil) {
        invokeHighlight("removeHighlightsInCurrentSelection", fallback: fallbackDraft ?? activeSelectionClip, action: "remove", trigger: "selection_popover")
    }
    internal func clearPageHighlights() {
        invokeHighlight("clearPageHighlights", fallback: nil, action: "clear", includeArg: false, trigger: "context_menu")
    }
    fileprivate func highlightCurrentSelectionFromContextMenu() {
        invokeHighlight("highlightCurrentSelection", fallback: activeSelectionClip, action: "add", trigger: "context_menu")
    }
    fileprivate func removeHighlightsFromContextMenu() {
        invokeHighlight("removeHighlightsInCurrentSelection", fallback: activeSelectionClip, action: "remove", trigger: "context_menu")
    }

    private func invokeHighlight(
        _ method: String, fallback: SelectionClipDraft?, action: String, includeArg: Bool = true, trigger: String = "control"
    ) {
        guard let webView else { return }
        let draftSnapshot = fallback
        let args = includeArg ? [Self.highlightFallbackJSONLiteral(from: draftSnapshot)] : []
        let missing = #"JSON.stringify({ ok: false, action: "none", reason: "bridge_unavailable" })"#
        let script = Self.bridgeInvokeJS(method, args: args, returnExpr: "JSON.stringify(r)", missingReturn: missing)
        activeSelectionClip = nil
        evalJS(script, in: webView) { this, _, result, error in
            guard error == nil, let jsonStr = result as? String, let dict = WebSharedJSON.decodeDict(from: jsonStr) else {
                let reason = error != nil ? "eval_error" : "invalid_result"
                this.recordHighlightActionObservability(
                    action: action, ok: false, reason: reason, count: this.selectionState.pageHighlightCount,
                    selectedText: draftSnapshot?.selectedText ?? "", contextSentence: draftSnapshot?.contextSentence ?? "",
                    trigger: trigger
                )
                this.onHighlightActionFailed?(Self.highlightFailureMessage(reason: reason, action: action))
                return
            }
            this.applyHighlightActionResult(dict, requestedAction: action, fallbackDraft: draftSnapshot, trigger: trigger)
        }
    }

    private static func highlightFallbackJSONLiteral(from draft: SelectionClipDraft?) -> String {
        guard let draft,
              let data = try? JSONSerialization.data(withJSONObject: [
                  "selected_text": draft.selectedText, "context_sentence": draft.contextSentence,
                  "highlight_start": draft.highlightStart, "highlight_end": draft.highlightEnd, "source_url": draft.sourceURL,
              ]),
              let raw = String(data: data, encoding: .utf8) else { return "null" }
        return raw.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func highlightFailureMessage(reason: String, action: String?) -> String {
        let map = ["too_long": "选区过长，请分段高亮", "bridge_unavailable": "页面尚未就绪，请稍后再试", "editable": "输入框内不支持高亮"]
        if let msg = map[reason] { return msg }
        return action == "remove" ? "未能取消高亮，请重新划选" : (action == "clear" ? "未能清除本页高亮，请重试" : "当前选区无法高亮，请重新划选")
    }

    private func recordHighlightActionObservability(
        action: String, ok: Bool, reason: String, count: Int,
        selectedText: String, contextSentence: String, trigger: String
    ) {
        guard let recorder = observabilityRecorder else { return }
        let resolvedAction = action.webLowerTrimmed.isEmpty ? "unknown" : action.webLowerTrimmed
        let cappedText = ObsSanitizer.capLearningContent(selectedText.webTrimmed, maxLength: 500)
        let cappedContext = ObsSanitizer.capLearningContent(contextSentence.webTrimmed, maxLength: 500)
        let resolvedURL = webView?.url ?? currentURL
        let hp = Self.hostPath(for: resolvedURL)
        var meta: [String: String] = [
            "action": resolvedAction,
            "ok": ok ? "true" : "false",
            "count": "\(count)",
            "trigger": trigger,
        ]
        if !ok && !reason.isEmpty { meta["reason"] = ObsSanitizer.capLearningContent(reason, maxLength: 64) }
        if !hp.combined.isEmpty { meta["host_path"] = hp.combined }
        if let resolvedURL { meta["url"] = ObsSanitizer.sanitizeURL(resolvedURL.absoluteString) }
        if !cappedContext.isEmpty { meta["context_sentence"] = cappedContext }
        recorder.recordClick(
            controlId: "web_highlight_\(resolvedAction)",
            surface: "practice.web",
            source: "native",
            eventType: trigger == "web_shortcut" ? .hotkeyAction : .uiClick,
            entityType: "web_highlight",
            entityId: resolvedAction,
            meta: meta
        )
        recorder.recordInputEvent(
            surface: "practice.web",
            fieldName: "web_highlight",
            action: resolvedAction,
            contentText: cappedText,
            previousText: nil,
            source: "native",
            entityType: "web_highlight",
            entityId: hp.combined,
            trigger: trigger,
            outcome: ok ? "ok" : (reason.isEmpty ? "failed" : reason),
            meta: meta
        )
    }

    private func applyHighlightActionResult(
        _ dict: [String: Any], requestedAction: String? = nil,
        fallbackDraft: SelectionClipDraft? = nil, trigger: String = "control"
    ) {
        if let count = WebSharedJSON.intValue(dict["count"]) { selectionState.updatePageHighlightCount(count) }
        let ok = (dict["ok"] as? Bool) == true
        let rawAction = (dict["action"] as? String)?.webLowerTrimmed ?? ""
        let resolvedAction = (!rawAction.isEmpty && rawAction != "none") ? rawAction : (requestedAction ?? "unknown")
        let reason = (dict["reason"] as? String)?.webTrimmed ?? ""
        let selectedText = (dict["selected_text"] as? String)?.webTrimmed ?? fallbackDraft?.selectedText ?? ""
        let contextSentence = (dict["context_sentence"] as? String)?.webTrimmed ?? fallbackDraft?.contextSentence ?? ""
        recordHighlightActionObservability(
            action: resolvedAction, ok: ok, reason: reason, count: selectionState.pageHighlightCount,
            selectedText: selectedText, contextSentence: contextSentence, trigger: trigger
        )
        guard ok else {
            onHighlightActionFailed?(Self.highlightFailureMessage(reason: reason, action: requestedAction))
            return
        }
        if let msg = ["added": "已高亮", "removed": "已取消高亮", "cleared": "已清除高亮"][rawAction] {
            onHighlightStatusChanged?(msg)
        }
    }

    private static let isSiteHiddenJSSnippet = """
    const isSiteHidden = (el) => {
      for (let c = el, d = 0; c && c.nodeType === 1 && d < 8; c = c.parentElement, d += 1) {
        if (c.hidden === true || (c.getAttribute && (c.getAttribute("hidden") !== null || c.getAttribute("aria-hidden") === "true")) || (c.style && (c.style.display === "none" || c.style.visibility === "hidden"))) return true;
      }
      return false;
    };
    """

    public func triggerLogin() {
        guard let webView else { return }
        beginAwaitingLoginCompletion()
        let script = """
        (() => {
          try { if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.armLoginWatch === "function") window.__ieltsWorkbenchBridge.armLoginWatch(); } catch (_) {}
          \(Self.isSiteHiddenJSSnippet)
          const sels = ['[class*="style_button-ieltsLogin__"]', '[class*="button-ieltsLogin__"]', '[class*="style_button-Login__"]', '[class*="button-Login__"]', '.user-login-btn', '[class*="UserInfo_login__"]', '[class*="style_login-box__"] button', '[class*="style_login-box__"] a', '[class*="login-box__"] button', '[class*="login-box__"] a'];
          for (const sel of sels) { for (const btn of document.querySelectorAll(sel)) { if (btn && !isSiteHidden(btn) && typeof btn.click === "function") { btn.click(); return true; } } }
          try {
            const done = (res) => { try { if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.checkLoginState === "function") window.__ieltsWorkbenchBridge.checkLoginState("dxlogin_resolved"); } catch (_) {} if (res) window.location.reload(); };
            if (window.dxlogin && typeof window.dxlogin.telLogin === "function") { Promise.resolve(window.dxlogin.telLogin()).then(done).catch(() => {}); return true; }
            if (window.dxlogin && typeof window.dxlogin.miniLogin === "function") { Promise.resolve(window.dxlogin.miniLogin({})).then(done).catch(() => {}); return true; }
          } catch (_) {}
          return false;
        })();
        """
        evalJS(script, in: webView) { this, _, result, error in
            let triggered = (error == nil) && ((result as? Bool) ?? ((result as? NSNumber)?.boolValue ?? false))
            this.handleTriggerLoginEvaluation(
                triggered: triggered,
                errorDetail: error.map { ObsSanitizer.sanitizeText($0.localizedDescription, maxLength: 200) }
            )
        }
    }

    public func handleTriggerLoginEvaluation(triggered: Bool, errorDetail: String? = nil) {
        guard !triggered else { return }
        clearAwaitingLoginCompletion()
        let reason = (errorDetail?.isEmpty == false) ? "js_error" : "no_login_trigger"
        var meta: [String: String] = ["event": "trigger_login_failed", "reason": reason]
        if let errorDetail, !errorDetail.isEmpty { meta["error_detail"] = errorDetail }
        Self.logger.warning("triggerLogin did not open login UI (reason=\(reason, privacy: .public))")
        recordWebHealthEvent(entityType: "auth", entityId: "trigger_login_failed", meta: meta)
        if let wv = webView, isEffectiveWebViewVisible, !wv.isLoading {
            scheduleLoginStateChecks(in: wv)
        }
    }

    private func injectLateCaptureBridge(
        in webView: WKWebView, caller: String, prefix: String, url: URL?, withTimeout: Bool
    ) async -> (injected: Bool, errorDetail: String?) {
        _ = await Self.loadCaptureBridgeSourceIfNeeded()
        guard let injectScript = Self.cachedLateCaptureBridgeScript else {
            Self.logger.warning("\(caller, privacy: .public) late capture bridge skipped: source missing on disk")
            recordWebHealthEvent(
                entityType: "script", entityId: "late_bridge_source_missing", url: url,
                meta: ["event": "late_bridge_source_missing", "caller": caller]
            )
            return (false, nil)
        }
        do {
            if withTimeout { _ = try await evaluateStringResultWithTimeout(webView: webView, script: injectScript) }
            else if let testEval = jsEvaluatorForTesting {
                let outcome = testEval(injectScript, webView)
                if let error = outcome.error { throw error }
            } else { _ = try await webView.evaluateJavaScript(injectScript) }
            let okId = "\(prefix)late_bridge_injected"
            recordWebHealthEvent(entityType: "script", entityId: okId, url: url, meta: ["event": okId, "status": "ok"])
            return (true, nil)
        } catch {
            let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
            let failId = "\(prefix)late_bridge_inject_failed"
            Self.logger.warning("\(caller, privacy: .public) late capture bridge install failed: \(desc, privacy: .public)")
            recordWebHealthEvent(
                entityType: "script", entityId: failId, url: url,
                meta: ["event": failId, "error_detail": desc],
                recentErrorCode: failId, recentErrorMessage: "\(caller) late capture bridge install failed: \(desc)"
            )
            return (false, desc)
        }
    }

    public func captureCurrentPageWithContext() async throws -> (draft: CaptureDraft, context: CaptureRunContext) {
        let runId = UUID().uuidString.lowercased()
        let activeURL = webView?.url ?? currentURL
        let activeUrlString = activeURL?.absoluteString ?? ""
        let fallbackAttemptGroupID = resolveAttemptGroupID(explicit: nil, for: activeURL)
        let traceSpan = observabilityRecorder?.startTrace(
            name: "manual_capture", kind: .captureStage, attributes: ["trigger": "manual_capture", "run_id": runId],
            persistPerfSample: false
        )
        func failManual(
            _ outcome: ObsCaptureOutcome, code: String, detail: String? = nil, evalJsMs: Double? = nil, error: Error
        ) throws -> Never {
            var meta: [String: String] = ["trigger_source": "manual_capture"]
            if let evalJsMs, evalJsMs.isFinite { meta["eval_js_ms"] = String(format: "%.2f", max(0, evalJsMs)) }
            if let traceFields = traceSpan?.context.metaFields() {
                for (k, v) in traceFields { meta[k] = v }
            }
            _ = traceSpan?.end(status: .error, attributes: ["error_code": code])
            recordFailureRun(
                runId: runId, sourceUrl: activeUrlString, outcome: outcome, code: code, detail: detail ?? error.localizedDescription,
                metaJSON: ObsCompactJSON.encodeDictionary(meta), attemptGroupID: fallbackAttemptGroupID
            )
            throw error
        }
        guard let webView else { try failManual(.incomplete, code: "web_view_not_ready", error: KoolearnWebError.webViewNotReady) }
        let evalScript = Self.bridgeInvokeJS("capture", returnExpr: "JSON.stringify(r)")
        var jsonString: String?
        var lateErr: String?
        let evalStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        func elapsedEvalMs() -> Double {
            Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- evalStartNs) / 1_000_000.0
        }
        do {
            jsonString = try await evaluateStringResultWithTimeout(webView: webView, script: evalScript)
            if jsonString == nil {
                let late = await injectLateCaptureBridge(
                    in: webView, caller: "manual_capture", prefix: "manual_", url: activeURL, withTimeout: true
                )
                lateErr = late.errorDetail
                if Self.cachedLateCaptureBridgeScript != nil {
                    jsonString = try await evaluateStringResultWithTimeout(webView: webView, script: evalScript)
                }
            }
        } catch {
            let detail = lateErr.map { "\(error.localizedDescription) (bridge_inject: \($0))" }
            try failManual(.incomplete, code: "capture_evaluation_failed", detail: detail, evalJsMs: elapsedEvalMs(), error: error)
        }
        let evalJsMs = elapsedEvalMs()
        guard let payloadString = jsonString else {
            let detail = lateErr.map { "bridgeNotLoaded (bridge_inject: \($0))" }
            try failManual(.incomplete, code: "bridge_not_loaded", detail: detail, evalJsMs: evalJsMs, error: KoolearnWebError.bridgeNotLoaded)
        }
        guard let payloadData = payloadString.data(using: .utf8) else {
            try failManual(.parseError, code: "invalid_capture_payload_utf8", evalJsMs: evalJsMs, error: KoolearnWebError.invalidCapturePayload)
        }
        let recorder = observabilityRecorder
        let traceCtx = traceSpan?.context
        let parseResult = await Task.detached(priority: .userInitiated) {
            KoolearnCaptureParser.parseWithDiagnostics(
                payloadData: payloadData, observabilityRecorder: recorder, trace: traceCtx, runId: runId
            )
        }.value
        let resolvedSourceUrl = parseResult.sourceUrl.isEmpty ? activeUrlString : parseResult.sourceUrl
        let resolvedAttemptGroupID = resolveAttemptGroupID(
            explicit: parseResult.bridgeTelemetry?.attemptGroupID, for: URL(string: resolvedSourceUrl) ?? activeURL
        )
        recorder?.recordCaptureStage(
            stage: .bridgeExtract, durationMs: parseResult.bridgeTelemetry?.jsCaptureMs ?? evalJsMs,
            runId: runId, pageKind: parseResult.pageKind, attemptGroupId: resolvedAttemptGroupID,
            trace: traceCtx, extra: ["trigger_source": "manual_capture"]
        )
        let resolvedFp = Self.captureFingerprint(for: parseResult.draft, fallback: parseResult.outerFingerprint)
        let isInvalidJSON = (parseResult.errorCode == "invalid_json" || parseResult.errorCode == "invalid_json_root")
        let priorFailureSummary: String? = isInvalidJSON
            ? "\(parseResult.errorCode ?? "invalid_json"): \(ObsSanitizer.sanitizeText(parseResult.errorDetail ?? "Invalid capture JSON", maxLength: 160))"
            : nil
        let context = CaptureRunContext(
            runId: runId, sourceUrl: resolvedSourceUrl, fingerprint: resolvedFp,
            triggerSource: "manual_capture", payloadData: payloadData, parseResult: parseResult,
            evalJsMs: evalJsMs, attemptGroupIDFallback: resolvedAttemptGroupID,
            priorFailureSummary: priorFailureSummary, traceContext: traceCtx
        )
        _ = recordInvalidJSONFailureIfNeeded(
            parseResult: parseResult, context: context, fp: resolvedFp, payloadData: payloadData, persistRaw: false
        )
        _ = traceSpan?.end(status: isInvalidJSON ? .error : .ok, attributes: ["page_kind": parseResult.pageKind])
        scheduleProactiveMediaClone(for: parseResult.draft, dwell: .zero)
        return (parseResult.draft, context)
    }

    nonisolated public func cacheRemoteMediaWithDiagnostics(
        _ draft: CaptureDraft, attachmentStore: AttachmentStore,
        trace: ObsTraceContext? = nil, runId: String? = nil
    ) async -> KoolearnMediaDownloader.MediaCacheOutcome {
        await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: draft, attachmentStore: attachmentStore, trace: trace, runId: runId
        )
    }

    internal func getOrCreateWebView() -> WKWebView {
        if let existing = webView {
            if existing.superview != nil { existing.removeFromSuperview() }
            existing.pageZoom = CGFloat(pageZoom)
            return existing
        }

        let contentController = WKUserContentController()
        let messageProxy = WeakScriptMessageHandler(controller: self)
        ScriptMessageName.allNames.forEach { contentController.add(messageProxy, name: $0) }
        installUserScripts(on: contentController, pureModeEnabled: isPureModeEnabled)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = contentController
        config.allowsAirPlayForMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = KoolearnFocusWebView(frame: .zero, configuration: config)
        wv.controller = self
        wv.allowsBackForwardNavigationGestures = true
        wv.allowsMagnification = false
        wv.customUserAgent = Self.desktopSafariUserAgent
        wv.pageZoom = CGFloat(pageZoom)
        wv.isHidden = !isEffectiveWebViewVisible

        let delegate = WebViewNavigationDelegate(controller: self)
        wv.navigationDelegate = delegate
        wv.uiDelegate = delegate
        navigationBridge = delegate
        webView = wv

        let cookieObs = WeakCookieStoreObserver(controller: self)
        config.websiteDataStore.httpCookieStore.add(cookieObs)
        cookieObserver = cookieObs
        teardownBox.register(webView: wv, messageNames: ScriptMessageName.allNames, cookieObserver: cookieObs)
        attachKVO(to: wv)

        let initialURL = pendingURL ?? activeTab.url
        let initialLoadGen = explicitLoadGeneration
        pendingURL = nil

        if let ruleList = compiledRuleList {
            if isPureModeEnabled { contentController.add(ruleList) }
            wv.load(URLRequest(url: initialURL))
        } else {
            Task { @MainActor [weak self, weak wv] in
                guard let self, let wv else { return }
                await self.ensureAndAttachPureModeRuleListIfNeeded(to: wv)
                if self.explicitLoadGeneration == initialLoadGen && wv.url == nil && !wv.isLoading {
                    let resolved = self.pendingURL ?? initialURL
                    self.pendingURL = nil
                    wv.load(URLRequest(url: resolved))
                }
            }
        }
        return wv
    }

    public func redirectMarketingEntryIfNeeded(url: URL, in webView: WKWebView? = nil, checkThrottle: Bool = true) -> Bool {
        guard isPureModeEnabled && Self.shouldRedirectMarketingEntry(url: url) else { return false }
        if !checkThrottle || allowMarketingRedirect() {
            recordNavigationPolicyEvent(entityId: "marketing_inpage_redirected", url: url, isMainFrame: true)
            if activeTab != .cambridge { activeTab = .cambridge }
            webView?.load(URLRequest(url: KoolearnPracticeTab.cambridge.url))
        } else {
            recordNavigationPolicyEvent(entityId: "marketing_inpage_redirect_throttled", url: url, isMainFrame: true)
        }
        return true
    }

    internal func handleNavigationCommitted(in webView: WKWebView) {
        let previousURL = lastLoadedURL ?? currentURL
        let preserveSettledLogin: Bool = {
            guard !isAwaitingLoginCompletion,
                  loginAuthConfirmedValue == true,
                  let prev = previousURL, let next = webView.url,
                  Self.isAllowedPracticeURL(prev), Self.isAllowedPracticeURL(next),
                  !Self.isKoolearnLogoutURL(next)
            else { return false }
            return true
        }()
        didCommitCurrentNavigation = true
        didLastNavigationFail = false
        lastNavigationError = nil
        navigationGeneration &+= 1
        if preserveSettledLogin {
            loginAuthConfirmedGeneration = navigationGeneration
        }
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        applyDesiredZoom(to: webView)
        activeSelectionClip = nil
        if let url = webView.url {
            if Self.isKoolearnLogoutURL(url) {
                applyLoginStateSignal(loggedIn: false, confidence: .authoritative, source: "navigation_commit", reason: "logout_url")
            }
            cancelProactivePrefetchIfRouteChanged(to: url)
            lastLoadedURL = url
            if redirectMarketingEntryIfNeeded(url: url, in: webView) { return }
            syncActiveTab(for: url)
        }
        syncPureModeStateIfNeeded(in: webView)
        injectGeistWebFontIfNeeded(in: webView)
    }

    internal func handleNavigationFinished(in webView: WKWebView) {
        let alreadyCommitted = didCommitCurrentNavigation
        didCommitCurrentNavigation = false
        didLastNavigationFail = false
        applyDesiredZoom(to: webView)
        if let url = webView.url, isPureModeEnabled && Self.shouldRedirectMarketingEntry(url: url) {
            if !alreadyCommitted { _ = redirectMarketingEntryIfNeeded(url: url, in: webView) }
            return
        }
        if !alreadyCommitted {
            handleNavigationCommitted(in: webView)
            didCommitCurrentNavigation = false
        }
        let isLogout = Self.isKoolearnLogoutURL(webView.url)
        var shouldDetectLogin = false
        if isLogout {
            applyLoginStateSignal(loggedIn: false, confidence: .authoritative, source: "navigation_finish", reason: "logout_url")
        } else if isEffectiveWebViewVisible {
            needsLoginStateCheckWhenVisible = false
            shouldDetectLogin = !isBridgeLoginSettledForCurrentNav
        } else {
            needsLoginStateCheckWhenVisible = true
        }
        injectGeistWebFontIfNeeded(in: webView)
        let shouldSyncHighlights = Self.shouldSyncPageHighlights(for: webView.url)
        if !shouldSyncHighlights && selectionState.pageHighlightCount != 0 {
            selectionState.updatePageHighlightCount(0)
        }
        guard let url = webView.url, Self.isAllowedPracticeURL(url) else { return }
        coalesceNavigationSync(
            in: webView,
            url: url,
            syncRoute: Self.isAutoCaptureResultURL(url),
            syncHighlights: shouldSyncHighlights,
            detectLogin: shouldDetectLogin,
            allowLateBridgeInstall: true
        )
    }

    public static func isAutoCaptureResultURL(_ url: URL?) -> Bool {
        guard let url, isAllowedPracticeURL(url) else { return false }
        let s = url.path.lowercased().split(separator: "/")
        guard !s.isEmpty, !(s.count >= 2 && s[0] == "ielts" && ["practice", "my", "user", "account", "history", "record", "records"].contains(s[1])),
              !s.contains("end"), !s.contains("list"), !s.contains("history"), !s.contains("records"),
              !(s.count >= 3 && s[0] == "ielts" && ["mock", "newmock", "paper"].contains(s[1]) && s[2] == "result")
        else { return false }
        return s.contains("result") || s.contains("analysis") || s.contains("report")
            || (s.count >= 3 && s[0] == "ielts" && ["listen", "read", "write"].contains(s[1]) && s[2] == "detail")
    }

    public static func makeCoalescedNavigationSyncScript(
        urlString: String,
        syncRoute: Bool,
        syncHighlights: Bool,
        detectLogin: Bool
    ) -> String {
        let urlLiteral = WebSharedJSON.jsStringLiteral(urlString)
        let routeFlag = syncRoute ? "true" : "false"
        let highlightsFlag = syncHighlights ? "true" : "false"
        let loginFlag = detectLogin ? "true" : "false"
        return """
        (() => {
          const b = window.__ieltsWorkbenchBridge;
          const installed = Boolean(window.__ieltsWorkbenchBridge && window.__ieltsWorkbenchBridge.__installed);
          const out = { installed };
          if (installed) {
            if (\(routeFlag) && typeof b.syncRouteFromHost === "function") {
              try { out.route_synced = Boolean(b.syncRouteFromHost(\(urlLiteral))); } catch (_) { out.route_synced = false; }
            }
            if (\(highlightsFlag) && typeof b.getPageHighlightState === "function") {
              try {
                if (typeof b.renderHighlights === "function") b.renderHighlights();
                out.highlights = b.getPageHighlightState();
              } catch (_) {}
            }
            if (\(loginFlag) && typeof b.detectLoginState === "function") {
              try { out.login = b.detectLoginState(); } catch (_) {}
            }
          }
          return JSON.stringify(out);
        })();
        """
    }

    private func applyCoalescedLoginSignal(_ loginDict: [String: Any]?, in webView: WKWebView) {
        guard isEffectiveWebViewVisible else {
            if !isBridgeLoginSettledForCurrentNav { needsLoginStateCheckWhenVisible = true }
            return
        }
        guard !isBridgeLoginSettledForCurrentNav else { return }
        let confidence = loginDict.flatMap { KoolearnLoginSignalConfidence(rawValue: ($0["confidence"] as? String) ?? "") } ?? .none
        let rawReason = loginDict?["reason"] as? String
        let rawSource = loginDict?["source"] as? String
        let settled = applyLoginStateSignal(
            loggedIn: loginDict?["logged_in"] as? Bool,
            confidence: confidence,
            isFinalCheck: false,
            awaitingLogin: isAwaitingLoginCompletion,
            source: rawSource ?? "navigation_finish",
            reason: rawReason
        )
        if !settled && !isBridgeLoginSettledForCurrentNav {
            scheduleLoginStateChecks(in: webView, awaitingLogin: isAwaitingLoginCompletion, afterPiggyback: true)
        }
    }

    public static func isBridgeRecoveryEligibleURL(_ url: URL?) -> Bool {
        guard let url, isAllowedPracticeURL(url) else { return false }
        if isAutoCaptureResultURL(url) { return true }
        let s = url.path.lowercased().split(separator: "/")
        guard s.count >= 3, s[0] == "ielts",
              !["practice", "my", "user", "account", "history", "record", "records"].contains(s[1]),
              !s.contains("end"), !s.contains("list"), !s.contains("history"), !s.contains("records"),
              !(s.count >= 3 && ["mock", "newmock", "paper"].contains(s[1]) && s[2] == "result")
        else { return false }
        if ["write", "speak"].contains(s[1]) && (s[2] == "answer" || s[2].hasSuffix(".html")) { return true }
        return false
    }

    private static func inferredPageKind(for url: URL?) -> String {
        guard let path = url?.path.lowercased() else { return "unknown" }
        if path.contains("/write/report") { return "writing_report" }
        if path.contains("/analysis/write") { return "mock_writing_analysis" }
        if path.contains("/write/") { return path.contains("/answer") ? "writing_submit" : "writing_result" }
        if path.contains("/speak/") { return path.contains("/answer") ? "speaking_answer" : "speaking_detail" }
        if path.contains("/analysis/listen") { return "mock_listening_analysis" }
        if path.contains("/analysis/read") { return "mock_reading_analysis" }
        if path.contains("/listen/") { return "listening_result" }
        if path.contains("/read/") { return "reading_result" }
        if path.contains("/analysis/") { return "mock_analysis" }
        return "unknown"
    }

    @discardableResult
    public func reportLateBridgeInjectionFailure(url: URL, detail: String? = nil) -> Bool {
        guard Self.isBridgeRecoveryEligibleURL(url) else { return false }
        let event = AutoCaptureFailureEvent(
            reason: "bridge_not_loaded",
            url: url.absoluteString,
            pageKind: Self.inferredPageKind(for: url),
            fingerprint: "",
            retries: 0,
            triggerSource: "late_bridge_inject",
            detail: detail ?? "late_bridge_inject_failed"
        )
        handleAutoCaptureFailure(event)
        return true
    }

    private func coalesceNavigationSync(
        in webView: WKWebView,
        url: URL,
        syncRoute: Bool,
        syncHighlights: Bool,
        detectLogin: Bool,
        allowLateBridgeInstall: Bool
    ) {
        guard Self.isAllowedPracticeURL(url) else { return }
        let expectedGen = navigationGeneration
        let script = Self.makeCoalescedNavigationSyncScript(
            urlString: url.absoluteString,
            syncRoute: syncRoute,
            syncHighlights: syncHighlights,
            detectLogin: detectLogin
        )
        evalJS(script, in: webView) { this, webView, result, error in
            if let error {
                let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
                Self.logger.warning("Capture bridge presence check failed: \(desc, privacy: .public)")
                this.recordWebHealthEvent(
                    entityType: "script", entityId: "bridge_presence_check_failed", url: webView.url ?? url,
                    meta: ["event": "bridge_presence_check_failed", "error_detail": desc]
                )
                if detectLogin, this.navigationGeneration == expectedGen,
                   this.isEffectiveWebViewVisible, !this.isBridgeLoginSettledForCurrentNav {
                    this.scheduleLoginStateChecks(in: webView, awaitingLogin: this.isAwaitingLoginCompletion)
                }
                return
            }
            guard this.navigationGeneration == expectedGen,
                  let activeURL = webView.url, Self.isAllowedPracticeURL(activeURL) else { return }
            let dict = result.flatMap(WebSharedJSON.decodeDict(from:))
            let installed = (dict?["installed"] as? Bool) ?? ((dict?["installed"] as? NSNumber)?.boolValue ?? false)
            if installed {
                if syncHighlights,
                   let hlDict = dict?["highlights"] as? [String: Any],
                   let count = WebSharedJSON.intValue(hlDict["count"]) {
                    this.selectionState.updatePageHighlightCount(count)
                }
                if detectLogin {
                    this.applyCoalescedLoginSignal(dict?["login"] as? [String: Any], in: webView)
                }
                return
            }
            guard allowLateBridgeInstall else {
                if detectLogin && this.isEffectiveWebViewVisible && !this.isBridgeLoginSettledForCurrentNav {
                    this.scheduleLoginStateChecks(in: webView, awaitingLogin: this.isAwaitingLoginCompletion)
                }
                return
            }
            Task { @MainActor [weak this, weak webView] in
                guard let this, let webView, this.navigationGeneration == expectedGen else { return }
                let late = await this.injectLateCaptureBridge(
                    in: webView, caller: "deferred_install", prefix: "", url: activeURL, withTimeout: false
                )
                guard this.navigationGeneration == expectedGen else { return }
                if late.injected {
                    let replayURL = (webView.url.flatMap { Self.isAllowedPracticeURL($0) ? $0 : nil }) ?? activeURL
                    this.coalesceNavigationSync(
                        in: webView,
                        url: replayURL,
                        syncRoute: syncRoute || Self.isAutoCaptureResultURL(replayURL),
                        syncHighlights: syncHighlights,
                        detectLogin: detectLogin,
                        allowLateBridgeInstall: false
                    )
                } else {
                    this.reportLateBridgeInjectionFailure(
                        url: activeURL,
                        detail: late.errorDetail ?? "late_bridge_source_missing"
                    )
                    if detectLogin && this.isEffectiveWebViewVisible && !this.isBridgeLoginSettledForCurrentNav {
                        this.scheduleLoginStateChecks(in: webView, awaitingLogin: this.isAwaitingLoginCompletion)
                    }
                }
            }
        }
    }

    internal func handleNavigationFailed(
        cancelled: Bool, error: Error? = nil, provisional: Bool = false, url: URL? = nil
    ) {
        didCommitCurrentNavigation = false
        if cancelled || error.map(WebSharedJSON.isURLCancelledError) == true { return }
        didLastNavigationFail = true
        loadProgress.updateLoading(false)
        if !hasResolvedLoginState { hasResolvedLoginState = true }
        let nsError = error as NSError?
        let domain = nsError?.domain ?? "unknown"
        let code = nsError?.code ?? 0
        let desc = ObsSanitizer.sanitizeText(error?.localizedDescription ?? "Navigation failed", maxLength: 256)
        lastNavigationError = desc
        let failingURL = (nsError?.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (nsError?.userInfo["NSErrorFailingURLStringKey"] as? String).flatMap(URL.init(string:))
            ?? url ?? webView?.url ?? currentURL
        let hp = Self.hostPath(for: failingURL)
        let entityId = provisional ? "provisional_navigation_failed" : "navigation_failed"
        Self.logger.error(
            "WebKit \(entityId, privacy: .public) (domain=\(domain, privacy: .public), code=\(code), host_path=\(hp.combined, privacy: .public)): \(desc, privacy: .public)"
        )
        recordWebHealthEvent(
            entityType: "navigation", entityId: entityId, url: failingURL,
            meta: [
                "event": "navigation_failed", "provisional": provisional ? "true" : "false",
                "error_domain": domain, "error_code": "\(code)", "error_detail": desc,
            ],
            recentErrorCode: "\(domain):\(code)",
            recentErrorMessage: "WebKit \(entityId) on \(hp.combined.isEmpty ? "unknown" : hp.combined): \(desc)"
        )
    }

    private func syncPureModeStateIfNeeded(in webView: WKWebView) {
        let current = webView.url
        let enabled = isPureModeEnabled
        if lastInstalledPureMode == enabled
            && !webView.configuration.userContentController.userScripts.isEmpty
            && !hasToggledPureModeInSession {
            lastSyncedPureMode = (navigationGeneration, current, enabled)
            return
        }
        if lastSyncedPureMode.gen == navigationGeneration && lastSyncedPureMode.url == current
            && lastSyncedPureMode.enabled == enabled { return }
        lastSyncedPureMode = (navigationGeneration, current, enabled)
        evalJS(KoolearnPurifier.togglePureModeJS(enabled: enabled), in: webView) { this, wv, _, error in
            if let error {
                this.handlePureModeScriptError(error, source: "syncPureMode", enabled: enabled, url: wv.url ?? current)
            }
        }
    }

    private static func shouldSyncPageHighlights(for url: URL?) -> Bool {
        guard let url, isAllowedPracticeURL(url) else { return false }
        let p = normalizedLowerPath(of: url)
        return p != "ielts/practice" && !p.hasPrefix("ielts/practice/") && !p.hasSuffix("/end") && !p.contains("/end/")
    }

    internal func handleWebContentProcessTerminated(in webView: WKWebView) {
        resetNavigationState(reason: "web_process_terminated", resetLoginAuth: true, clearFailureState: false)
        loadProgress.updateLoading(false)
        loadProgress.updateEstimatedProgress(0)
        let now = Date()
        contentProcessCrashTimestamps.removeAll { now.timeIntervalSince($0) > 30.0 }
        let attemptIndex = contentProcessCrashTimestamps.count
        let recentCrashCount = attemptIndex + 1
        let triggeredManualRecovery = attemptIndex >= Self.processCrashBackoffMs.count
        let targetURL = recoveryTargetURL(for: webView)
        let sanitizedURL = ObsSanitizer.sanitizeURL(targetURL.absoluteString)
        let hp = Self.hostPath(for: targetURL)
        let backoffMs = triggeredManualRecovery ? 0 : Self.processCrashBackoffMs[attemptIndex]

        Self.logger.error(
            "WKWebContent process terminated (crashes_in_30s=\(recentCrashCount), manual_recovery=\(triggeredManualRecovery), url=\(sanitizedURL, privacy: .public))"
        )
        recordWebHealthEvent(
            entityType: "web_process", entityId: "web_content_process_terminated", url: targetURL,
            meta: [
                "event": "web_content_process_terminated", "url": sanitizedURL, "crashes_in_30s": "\(recentCrashCount)",
                "needs_manual_reload": triggeredManualRecovery ? "true" : "false",
                "recovery_mode": triggeredManualRecovery ? "manual" : "auto_backoff", "backoff_ms": "\(backoffMs)",
            ],
            recentErrorCode: triggeredManualRecovery ? "web_process_terminated_manual" : "web_process_terminated",
            recentErrorMessage: "WKWebContent terminated (\(recentCrashCount)x in 30s, manual=\(triggeredManualRecovery)) on \(hp.combined.isEmpty ? sanitizedURL : hp.combined)"
        )
        observabilityRecorder?.recordPerfSample(
            kind: .stability, metricName: ObsPerfMetricName.crashCount, value: 1.0, unit: "count",
            meta: [
                "source": "wk_web_content", "crashes_in_30s": "\(recentCrashCount)",
                "needs_manual_reload": triggeredManualRecovery ? "true" : "false", "url": sanitizedURL,
            ]
        )
        observabilityRecorder?.recordErrorAndRecovery(
            category: .network, source: "KoolearnWebController",
            code: triggeredManualRecovery ? "web_process_terminated_manual" : "web_process_terminated",
            message: "WKWebContent terminated (\(recentCrashCount)x in 30s)", recovery: nil,
            extra: [
                "crashes_in_30s": "\(recentCrashCount)",
                "recovery_mode": triggeredManualRecovery ? "manual" : "auto_backoff", "backoff_ms": "\(backoffMs)",
            ]
        )

        guard !triggeredManualRecovery else {
            if !webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = true }
            return
        }
        contentProcessCrashTimestamps.append(now)
        scheduleManagedTask(.processRecovery) { [weak self, weak webView] in
            if backoffMs > 0 { try? await Task.sleep(for: .milliseconds(backoffMs), clock: .suspending) }
            guard !Task.isCancelled, let self, let webView else { return }
            self.prepareWebViewForRecovery(webView)
            await self.ensureAndAttachPureModeRuleListIfNeeded(to: webView)
            guard !Task.isCancelled else { return }
            self.observabilityRecorder?.recordErrorAndRecovery(
                category: .network, source: "KoolearnWebController", code: "web_process_auto_recovery",
                message: "Reloading WKWebView after process termination backoff", recovery: .reloadWeb,
                extra: ["crashes_in_30s": "\(recentCrashCount)", "backoff_ms": "\(backoffMs)"]
            )
            webView.load(URLRequest(url: targetURL))
        }
    }

    internal func allowMarketingRedirect() -> Bool {
        let now = Date()
        marketingRedirectTimestamps.removeAll { now.timeIntervalSince($0) > 10.0 }
        guard marketingRedirectTimestamps.count < 3 else { return false }
        marketingRedirectTimestamps.append(now)
        return true
    }

    nonisolated public static func isAllowedScriptMessage(name: String, origin: WebScriptMessageOrigin) -> Bool {
        guard origin.isMainFrame, origin.scheme.webLowerTrimmed == "https" else { return false }
        var host = origin.host.webLowerTrimmed
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        switch name {
        case ScriptMessageName.loginState:
            return isAllowedAuthSignalHost(host)
        case ScriptMessageName.autoCapture, ScriptMessageName.selection,
             ScriptMessageName.quickSaveSelection, ScriptMessageName.quickHighlight,
             ScriptMessageName.mediaDiscovered, ScriptMessageName.practiceActivity:
            return isAllowedPracticeHost(host)
        default:
            return false
        }
    }

    @discardableResult
    public func handleScriptMessage(name: String, body: Any, origin: WebScriptMessageOrigin) -> Bool {
        guard Self.isAllowedScriptMessage(name: name, origin: origin) else {
            let safeChannel = ObsSanitizer.sanitizeText(name, maxLength: 64)
            let safeScheme = ObsSanitizer.sanitizeText(origin.scheme.webLowerTrimmed, maxLength: 32)
            let safeHost = ObsSanitizer.sanitizeText(origin.host.webLowerTrimmed, maxLength: 128)
            Self.logger.warning(
                "Rejected untrusted WKScriptMessage (channel=\(safeChannel, privacy: .public), main_frame=\(origin.isMainFrame), scheme=\(safeScheme, privacy: .public), host=\(safeHost, privacy: .public))"
            )
            recordWebHealthEvent(
                entityType: "ipc_security", entityId: "rejected_script_message", url: origin.url,
                meta: [
                    "event": "rejected_script_message", "channel": safeChannel,
                    "is_main_frame": origin.isMainFrame ? "true" : "false",
                    "origin_scheme": safeScheme, "origin_host": safeHost,
                ]
            )
            return false
        }
        switch name {
        case ScriptMessageName.autoCapture: handleAutoCaptureMessage(body)
        case ScriptMessageName.selection:
            activeSelectionClip = (isPureModeEnabled && !(body is NSNull))
                ? (body as? [String: Any]).flatMap(parseSelectionClipDraft(from:)) : nil
        case ScriptMessageName.quickSaveSelection:
            guard isPureModeEnabled else { return true }
            emitQuickSaveSelection((body as? [String: Any]).flatMap(parseSelectionClipDraft(from:)))
        case ScriptMessageName.quickHighlight:
            guard isPureModeEnabled else { return true }
            let priorDraft = activeSelectionClip
            activeSelectionClip = nil
            if let dict = body as? [String: Any] {
                applyHighlightActionResult(dict, requestedAction: nil, fallbackDraft: priorDraft, trigger: "web_shortcut")
            }
        case ScriptMessageName.mediaDiscovered: handleMediaDiscoveredMessage(body)
        case ScriptMessageName.loginState: handleLoginStateMessage(body)
        case ScriptMessageName.practiceActivity: handlePracticeActivityMessage(body)
        default: return false
        }
        return true
    }

    private func emitQuickSaveSelection(_ draft: SelectionClipDraft?) {
        guard let draft else { return }
        onQuickSaveSelection?(draft)
        activeSelectionClip = nil
    }

    internal func triggerQuickSaveSelectionFromContextMenu() {
        guard isPureModeEnabled else { return }
        let fallbackDraft = activeSelectionClip
        guard let webView else { return emitQuickSaveSelection(fallbackDraft) }
        let script = Self.bridgeInvokeJS("extractSelectionFromDOM", returnExpr: "r ? JSON.stringify(r) : null")
        evalJS(script, in: webView) { this, _, result, _ in
            guard this.isPureModeEnabled else { return }
            let resolved = result.flatMap(WebSharedJSON.decodeDict(from:))
                .flatMap { this.parseSelectionClipDraft(from: $0) } ?? fallbackDraft
            this.emitQuickSaveSelection(resolved)
        }
    }

    public func receiveAutoCaptureMessage(_ body: Any) { handleAutoCaptureMessage(body) }

    public func receivePracticeActivityMessage(_ body: Any) { handlePracticeActivityMessage(body) }

    public nonisolated func drainPracticeActivityQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            practiceActivityQueue.async {
                continuation.resume()
            }
        }
    }

    public func drainPracticeActivityQueueForTesting() async {
        await drainPracticeActivityQueue()
    }

    nonisolated private static let blockedActivityPathTokens: [String] = [
        "login", "sso", "signin", "auth", "register", "logout",
        "account", "user", "pay", "vip", "order", "checkout",
    ]
    nonisolated private static let maxPracticeActivityBatchSize = 32
    nonisolated private static let allowedPracticeActivitySkills: Set<String> = [
        "listening", "reading", "writing", "speaking", "mock", "practice",
    ]

    nonisolated private static func hasBlockedActivityPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        if blockedActivityPathTokens.contains(where: { lower.contains($0) }) { return true }
        if let decoded = path.removingPercentEncoding?.lowercased(), decoded != lower {
            return blockedActivityPathTokens.contains(where: { decoded.contains($0) })
        }
        return false
    }

    nonisolated public static func isAllowedPracticeActivityURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.webTrimmed
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return false }
        guard url.scheme?.lowercased() == "https", let host = url.host, isAllowedPracticeHost(host) else { return false }
        return !hasBlockedActivityPath(url.path)
    }

    nonisolated private static func normalizedActivitySkill(_ raw: String) -> String {
        let lower = raw.webLowerTrimmed
        return allowedPracticeActivitySkills.contains(lower) ? lower : "practice"
    }

    nonisolated private static func resolveWebClickControlId(
        targetId: String, classPrefix: String, role: String, tag: String, qNum: Int?
    ) -> String {
        if !targetId.isEmpty { return ObsSanitizer.capLearningContent(targetId, maxLength: 96) }
        if let qNum, qNum > 0 { return "q_\(qNum)" }
        if !classPrefix.isEmpty { return ObsSanitizer.capLearningContent(classPrefix, maxLength: 96) }
        if !role.isEmpty { return ObsSanitizer.capLearningContent(role, maxLength: 64) }
        if !tag.isEmpty { return ObsSanitizer.capLearningContent(tag, maxLength: 32) }
        return "web_element"
    }

    nonisolated private static func activityTimestampISO(from rawMs: Any?) -> String? {
        guard let ms = WebSharedJSON.doubleValue(rawMs), ms.isFinite, ms > 1_000_000_000_000 else { return nil }
        return ObsTimestamp.formatISO8601(Date(timeIntervalSince1970: ms / 1000.0))
    }

    nonisolated private static func mapWebAudioAction(_ raw: String) -> ObsAudioEventAction? {
        switch raw.webLowerTrimmed {
        case "play": return .play
        case "pause": return .pause
        case "seeking", "seeked", "seek": return .seek
        case "ratechange", "rate_change": return .rateChange
        case "ended", "complete": return .complete
        default: return nil
        }
    }

    nonisolated private static func sanitizedActivityMetaJSON(_ meta: [String: String]) -> String? {
        guard !meta.isEmpty else { return nil }
        return ObsCompactJSON.encodeDictionary(ObsSanitizer.sanitizeMetaDictionary(meta))
    }

    nonisolated private static func recordPracticeInputEvent(
        recorder: ObservabilityRecorder,
        ts: String?,
        surface: String,
        entityType: String,
        payload: [String: Any],
        fieldName: String,
        action: String,
        entityId: String,
        trigger: String,
        contentText: String,
        previousText: String? = nil,
        outcome: String,
        meta: [String: String]
    ) {
        let jsHash = ObsSanitizer.capLearningContent(((payload["content_hash"] as? String)?.webTrimmed ?? ""), maxLength: 128)
        recorder.recordInputEvent(ObsInputEventDraft(
            ts: ts ?? "",
            source: "koolearn_web",
            surface: surface,
            fieldName: fieldName,
            action: action,
            entityType: entityType,
            entityId: entityId,
            trigger: trigger,
            contentText: contentText,
            previousText: previousText,
            contentHash: !jsHash.isEmpty ? jsHash : ObsSanitizer.sha256Hex(contentText),
            outcome: outcome,
            metaJSON: Self.sanitizedActivityMetaJSON(meta)
        ))
    }

    private func handlePracticeActivityMessage(_ body: Any) {
        guard let recorder = observabilityRecorder else { return }
        let payload: PracticeActivityMessagePayload
        if let rawJSON = body as? String {
            payload = .jsonString(rawJSON)
        } else if let dict = body as? [String: Any] {
            payload = .dictionary(SendablePracticeActivityDictionary(value: dict))
        } else {
            return
        }
        let fallbackURL = (webView?.url ?? currentURL)?.absoluteString ?? ""
        let metricsHandler = onPracticeActivityBatchProcessedForTesting
        practiceActivityQueue.async {
            let processedOffMainThread = !Thread.isMainThread
            let recordedCount = Self.processPracticeActivityPayload(
                payload,
                fallbackURL: fallbackURL,
                recorder: recorder
            )
            metricsHandler?(PracticeActivityWorkerThreadMetrics(
                processedOffMainThread: processedOffMainThread,
                recordedEventCount: recordedCount
            ))
        }
    }

    nonisolated private static func processPracticeActivityPayload(
        _ payload: PracticeActivityMessagePayload,
        fallbackURL: String,
        recorder: ObservabilityRecorder
    ) -> Int {
        guard let envelope = payload.decodeEnvelope(),
              WebSharedJSON.intValue(envelope["schema_version"]) == 1,
              let rawEvents = envelope["events"] as? [[String: Any]], !rawEvents.isEmpty
        else { return 0 }

        var recordedCount = 0
        for event in rawEvents.prefix(Self.maxPracticeActivityBatchSize) {
            let kind = (event["kind"] as? String)?.webLowerTrimmed ?? ""
            guard !kind.isEmpty else { continue }
            let rawRouteURL = ((event["route_url"] as? String)?.webTrimmed).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackURL
            guard Self.isAllowedPracticeActivityURL(rawRouteURL) else { continue }

            let safeRouteURL = ObsSanitizer.sanitizeURL(rawRouteURL)
            let skill = Self.normalizedActivitySkill((event["skill"] as? String) ?? "")
            let surface = "koolearn.\(skill)"
            let entityType = "koolearn_\(skill)"
            let passageKey = ObsSanitizer.capLearningContent(((event["passage_key"] as? String)?.webTrimmed ?? ""), maxLength: 160)
            let entityIdRaw = ObsSanitizer.capLearningContent(((event["entity_id"] as? String)?.webTrimmed ?? ""), maxLength: 128)
            let resultId = ObsSanitizer.capLearningContent(((event["result_id"] as? String)?.webTrimmed ?? ""), maxLength: 128)
            let isTrusted = (event["is_trusted"] as? Bool) ?? true
            let resolvedEntityId: String? = !entityIdRaw.isEmpty ? entityIdRaw : (!passageKey.isEmpty ? passageKey : nil)
            let ts = Self.activityTimestampISO(from: event["ts_ms"])
            let target = event["target"] as? [String: Any] ?? [:]
            let payload = event["payload"] as? [String: Any] ?? [:]

            let tag = ObsSanitizer.capLearningContent(((target["tag"] as? String)?.webLowerTrimmed ?? ""), maxLength: 32)
            let role = ObsSanitizer.capLearningContent(((target["role"] as? String)?.webLowerTrimmed ?? ""), maxLength: 32)
            let targetId = ObsSanitizer.capLearningContent(((target["id"] as? String)?.webTrimmed ?? ""), maxLength: 80)
            let qNum = WebSharedJSON.intValue(target["q_num"])
            let classPrefix = ObsSanitizer.capLearningContent(((target["class_prefix"] as? String)?.webTrimmed ?? ""), maxLength: 96)
            let label = ObsSanitizer.capLearningContent(((target["label"] as? String)?.webTrimmed ?? ""), maxLength: 120)

            var meta: [String: String] = ["route_url": safeRouteURL]
            if !passageKey.isEmpty { meta["passage_key"] = passageKey }
            if !resultId.isEmpty { meta["result_id"] = resultId }
            if let qNum, qNum > 0 { meta["q_num"] = "\(qNum)" }
            if !tag.isEmpty { meta["tag"] = tag }
            if !role.isEmpty { meta["role"] = role }
            if !targetId.isEmpty { meta["target_id"] = targetId }
            if !classPrefix.isEmpty { meta["class_prefix"] = classPrefix }
            if !label.isEmpty { meta["label"] = label }
            if !isTrusted { meta["is_trusted"] = "false" }

            switch kind {
            case "web_click":
                let controlId = Self.resolveWebClickControlId(
                    targetId: targetId, classPrefix: classPrefix, role: role, tag: tag, qNum: qNum
                )
                if let href = (payload["href"] as? String)?.webTrimmed, !href.isEmpty {
                    meta["href"] = ObsSanitizer.sanitizeURL(href)
                }
                if let inputType = (payload["input_type"] as? String)?.webLowerTrimmed, !inputType.isEmpty {
                    meta["input_type"] = ObsSanitizer.capLearningContent(inputType, maxLength: 32)
                }
                recorder.recordClick(
                    controlId: controlId,
                    surface: surface,
                    source: "koolearn_web",
                    eventType: .webClick,
                    entityType: entityType,
                    entityId: resolvedEntityId,
                    meta: meta,
                    ts: ts
                )
                recordedCount += 1

            case "web_route":
                let rawNext = ((payload["next_url"] as? String)?.webTrimmed).flatMap { $0.isEmpty ? nil : $0 } ?? rawRouteURL
                guard Self.isAllowedPracticeActivityURL(rawNext) else { continue }
                let safeNext = ObsSanitizer.sanitizeURL(rawNext)
                meta["next_url"] = safeNext
                if let rawPrev = (payload["prev_url"] as? String)?.webTrimmed,
                   !rawPrev.isEmpty, Self.isAllowedPracticeActivityURL(rawPrev) {
                    meta["prev_url"] = ObsSanitizer.sanitizeURL(rawPrev)
                }
                if let trigger = (payload["trigger"] as? String)?.webTrimmed, !trigger.isEmpty {
                    meta["trigger"] = ObsSanitizer.capLearningContent(trigger, maxLength: 48)
                }
                recorder.recordUIEvent(
                    type: .webRoute,
                    entityType: entityType,
                    entityId: resolvedEntityId ?? safeNext,
                    meta: meta,
                    ts: ts,
                    source: "koolearn_web",
                    surface: surface,
                    controlId: "route_change"
                )
                recordedCount += 1

            case "web_input_commit":
                let value = ObsSanitizer.capLearningContent((payload["value"] as? String) ?? "", maxLength: 500)
                let prevValue = (payload["prev_value"] as? String).map { ObsSanitizer.capLearningContent($0, maxLength: 500) }
                let fieldKey = ObsSanitizer.capLearningContent(((payload["field_key"] as? String)?.webTrimmed ?? ""), maxLength: 120)
                let trigger = ObsSanitizer.capLearningContent(((payload["trigger"] as? String)?.webTrimmed ?? "commit"), maxLength: 48)
                if !fieldKey.isEmpty { meta["field_key"] = fieldKey }
                Self.recordPracticeInputEvent(
                    recorder: recorder,
                    ts: ts,
                    surface: surface,
                    entityType: entityType,
                    payload: payload,
                    fieldName: "web_input_commit",
                    action: "commit",
                    entityId: resolvedEntityId ?? fieldKey,
                    trigger: trigger,
                    contentText: value,
                    previousText: prevValue,
                    outcome: "committed",
                    meta: meta
                )
                recordedCount += 1

            case "web_option_select":
                let value = ObsSanitizer.capLearningContent((payload["value"] as? String) ?? "", maxLength: 500)
                let fieldKey = ObsSanitizer.capLearningContent(((payload["field_key"] as? String)?.webTrimmed ?? ""), maxLength: 120)
                let trigger = ObsSanitizer.capLearningContent(((payload["trigger"] as? String)?.webTrimmed ?? "select"), maxLength: 48)
                if !fieldKey.isEmpty { meta["field_key"] = fieldKey }
                if let checked = payload["checked"] as? Bool { meta["checked"] = checked ? "true" : "false" }
                Self.recordPracticeInputEvent(
                    recorder: recorder,
                    ts: ts,
                    surface: surface,
                    entityType: entityType,
                    payload: payload,
                    fieldName: "web_option_select",
                    action: "select",
                    entityId: resolvedEntityId ?? fieldKey,
                    trigger: trigger,
                    contentText: value,
                    outcome: "selected",
                    meta: meta
                )
                recordedCount += 1

            case "web_draft_snapshot":
                let essayText = ObsSanitizer.capLearningContent(
                    (payload["essay_text"] as? String) ?? "", maxLength: ObsSanitizer.maxInputContentLength
                )
                let trigger = ObsSanitizer.capLearningContent(((payload["trigger"] as? String)?.webTrimmed ?? "snapshot"), maxLength: 48)
                if let taskType = (payload["task_type"] as? String)?.webTrimmed, !taskType.isEmpty {
                    meta["task_type"] = ObsSanitizer.capLearningContent(taskType, maxLength: 32)
                }
                if let wordCount = WebSharedJSON.intValue(payload["word_count"]) { meta["word_count"] = "\(wordCount)" }
                if let charCount = WebSharedJSON.intValue(payload["char_count"]) { meta["char_count"] = "\(charCount)" }
                if let charDelta = WebSharedJSON.intValue(payload["char_delta"]) { meta["char_delta"] = "\(charDelta)" }
                Self.recordPracticeInputEvent(
                    recorder: recorder,
                    ts: ts,
                    surface: surface,
                    entityType: entityType,
                    payload: payload,
                    fieldName: "web_draft_snapshot",
                    action: "draft_snapshot",
                    entityId: resolvedEntityId ?? "",
                    trigger: trigger,
                    contentText: essayText,
                    outcome: "captured",
                    meta: meta
                )
                recordedCount += 1

            case "web_submit":
                let endpoint = ObsSanitizer.capLearningContent(((payload["endpoint"] as? String)?.webTrimmed ?? "submit"), maxLength: 160)
                let method = ObsSanitizer.capLearningContent(((payload["method"] as? String)?.webTrimmed ?? ""), maxLength: 16)
                let httpStatus = WebSharedJSON.intValue(payload["http_status"])
                let bizStatus = WebSharedJSON.stringValue(payload["biz_status"])
                    .map { ObsSanitizer.capLearningContent($0.webTrimmed, maxLength: 48) } ?? ""
                let questionCode = ObsSanitizer.capLearningContent(((payload["question_code"] as? String)?.webTrimmed ?? ""), maxLength: 120)
                let rawEssay = (payload["essay_text"] as? String) ?? ""
                let rawAnswer = (payload["submitted_answer"] as? String) ?? ""
                let durationSec = WebSharedJSON.doubleValue(payload["duration_sec"])
                let isFormal = (payload["is_formal"] as? Bool) ?? true

                meta["endpoint"] = endpoint
                meta["is_formal"] = isFormal ? "true" : "false"
                if !method.isEmpty { meta["method"] = method }
                if let httpStatus { meta["http_status"] = "\(httpStatus)" }
                if !bizStatus.isEmpty { meta["biz_status"] = bizStatus }
                if !questionCode.isEmpty { meta["question_code"] = questionCode }
                if let durationSec, durationSec.isFinite, durationSec >= 0 {
                    meta["duration_sec"] = String(format: "%.2f", durationSec)
                }

                let submitEntityId = resolvedEntityId ?? (!questionCode.isEmpty ? questionCode : endpoint)
                recorder.recordUIEvent(
                    type: .webSubmit,
                    entityType: entityType,
                    entityId: submitEntityId,
                    meta: meta,
                    ts: ts,
                    source: "koolearn_web",
                    surface: surface,
                    controlId: endpoint
                )

                if !rawEssay.isEmpty || !rawAnswer.isEmpty {
                    let contentText: String
                    if !rawEssay.isEmpty {
                        contentText = ObsSanitizer.capLearningContent(rawEssay, maxLength: ObsSanitizer.maxInputContentLength)
                    } else {
                        contentText = ObsSanitizer.capLearningContent(rawAnswer, maxLength: 2_000)
                    }
                    let outcome = httpStatus.map { (200...299).contains($0) ? "http_\($0)" : "http_err_\($0)" } ?? "submitted"
                    Self.recordPracticeInputEvent(
                        recorder: recorder,
                        ts: ts,
                        surface: surface,
                        entityType: entityType,
                        payload: payload,
                        fieldName: "web_submit",
                        action: isFormal ? "submit" : "draft_snapshot",
                        entityId: submitEntityId,
                        trigger: endpoint,
                        contentText: contentText,
                        outcome: outcome,
                        meta: meta
                    )
                }
                recordedCount += 1

            case "web_audio":
                let rawAction = (payload["action"] as? String)?.webLowerTrimmed ?? ""
                guard let mappedAction = Self.mapWebAudioAction(rawAction) else { continue }
                let startSec = WebSharedJSON.doubleValue(payload["start_sec"]).flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
                let endSec = WebSharedJSON.doubleValue(payload["end_sec"]).flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
                let durationSec = WebSharedJSON.doubleValue(payload["duration_sec"]).flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
                let rate = WebSharedJSON.doubleValue(payload["playback_rate"]).flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
                let srcHash = ObsSanitizer.capLearningContent(((payload["src_hash"] as? String)?.webTrimmed ?? ""), maxLength: 64)
                let numericEntityId = Int64(entityIdRaw) ?? 0
                if !srcHash.isEmpty { meta["src_hash"] = srcHash }
                if !rawAction.isEmpty { meta["web_action"] = rawAction }
                let endReason = (mappedAction == .pause || mappedAction == .complete || mappedAction == .seek) ? rawAction : ""

                recorder.recordAudioEvent(
                    action: mappedAction,
                    playSessionId: srcHash,
                    source: "koolearn_web",
                    skill: skill,
                    barSurface: "koolearn_web_audio",
                    entityType: "koolearn_web",
                    entityId: numericEntityId,
                    trackKind: "web_audio",
                    fromSec: startSec,
                    toSec: endSec,
                    trackDurationSec: durationSec,
                    toRate: rate,
                    trigger: rawAction,
                    endReason: endReason,
                    meta: meta,
                    ts: ts
                )
                if let startSec, let endSec, endSec > startSec {
                    _ = recorder.recordAudioSpan(ObsAudioPlaySpanDraft(
                        ts: ts ?? "",
                        logId: 0,
                        partIndex: 0,
                        startSec: startSec,
                        endSec: endSec,
                        playbackRate: rate ?? 1.0,
                        trigger: "web:\(rawAction)",
                        skill: skill,
                        entityType: "koolearn_web",
                        entityId: numericEntityId,
                        barSurface: "koolearn_web_audio",
                        trackKind: "web_audio",
                        playSessionId: srcHash,
                        trackDurationSec: durationSec,
                        endReason: rawAction
                    ))
                }
                recordedCount += 1

            default:
                continue
            }
        }
        return recordedCount
    }

    fileprivate func recordWebContextMenuEvent(
        action: String, itemId: String, itemTitle: String? = nil, meta extra: [String: String] = [:]
    ) {
        guard let recorder = observabilityRecorder else { return }
        var meta = extra
        meta["action"] = action
        meta["item_id"] = itemId
        if let itemTitle, !itemTitle.webTrimmed.isEmpty {
            meta["item_title"] = ObsSanitizer.capLearningContent(itemTitle.webTrimmed, maxLength: 120)
        }
        let hp = Self.hostPath(for: webView?.url ?? currentURL)
        if !hp.combined.isEmpty { meta["host_path"] = hp.combined }
        recorder.recordClick(
            controlId: itemId == "webview_context_menu" ? "webview_context_menu" : "webview_context_menu.\(itemId)",
            surface: "practice.web",
            source: "native",
            eventType: .menuAction,
            entityType: "webview_context_menu",
            entityId: itemId,
            meta: meta
        )
    }

    private static func hostPath(for url: URL?) -> (host: String, path: String, combined: String) {
        let host = url?.host?.lowercased() ?? ""
        let path = url?.path ?? ""
        return (host, path, host.isEmpty ? path : "\(host)\(path)")
    }

    private func recordPracticeNavEvent(action: String, url: URL?, tab: KoolearnPracticeTab? = nil) {
        guard let recorder = observabilityRecorder else { return }
        var meta: [String: String] = ["action": action]
        if let tab { meta["tab"] = tab.rawValue }
        let hp = Self.hostPath(for: url)
        if !hp.host.isEmpty { meta["host"] = hp.host }
        if !hp.path.isEmpty { meta["path"] = hp.path }
        let entityId = hp.combined.isEmpty ? (tab?.rawValue ?? action) : hp.combined
        recorder.recordUIEvent(type: .practiceNav, entityType: "practice_route", entityId: entityId, meta: meta)
    }

    private func recordWebHealthEvent(
        entityType: String, entityId: String, url: URL? = nil, meta: [String: String] = [:],
        recentErrorCode: String? = nil, recentErrorMessage: String? = nil
    ) {
        guard let recorder = observabilityRecorder else { return }
        var payload = meta
        let resolvedURL = url ?? webView?.url ?? currentURL
        let hp = Self.hostPath(for: resolvedURL)
        if !hp.host.isEmpty && payload["host"] == nil { payload["host"] = hp.host }
        if !hp.path.isEmpty && payload["path"] == nil { payload["path"] = hp.path }
        if !hp.combined.isEmpty && payload["host_path"] == nil { payload["host_path"] = hp.combined }
        if let resolvedURL, payload["url"] == nil {
            payload["url"] = ObsSanitizer.sanitizeURL(resolvedURL.absoluteString)
        }
        recorder.recordUIEvent(type: .webHealth, entityType: entityType, entityId: entityId, meta: payload)
        if let recentErrorMessage, !recentErrorMessage.isEmpty {
            recorder.recordRecentError(
                source: "web:\(entityType)", code: recentErrorCode ?? entityId, message: recentErrorMessage
            )
        }
    }

    private func recordPureModeToggleEvent(enabled: Bool) {
        let hp = Self.hostPath(for: webView?.url ?? currentURL)
        Self.logger.info("Pure mode toggled (enabled=\(enabled), host_path=\(hp.combined, privacy: .public))")
        recordWebHealthEvent(
            entityType: "pure_mode", entityId: enabled ? "enabled" : "disabled",
            meta: ["event": "pure_mode_toggle", "enabled": enabled ? "true" : "false"]
        )
    }

    public func handlePureModeScriptError(_ error: Error, source: String, enabled: Bool, url: URL? = nil) {
        let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 180)
        KoolearnPurifier.logPurifierScriptError("\(source): \(desc)")
        let entityId = "\(source)_failed"
        recordWebHealthEvent(
            entityType: "pure_mode",
            entityId: entityId,
            url: url,
            meta: [
                "event": "pure_mode_script_failed",
                "source": source,
                "enabled": enabled ? "true" : "false",
                "error_detail": desc,
            ],
            recentErrorCode: entityId,
            recentErrorMessage: "Pure mode script failed (\(source), enabled=\(enabled)): \(desc)"
        )
    }

    public func recordWebRuntimeTelemetry(trigger: String, rawResult: Any?, error: Error?, url: URL?) {
        var meta: [String: String] = ["event": "js_runtime_stats", "trigger": trigger]
        var recentErrorCode: String?
        var recentErrorMessage: String?
        if let error {
            let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 180)
            meta["eval_error"] = desc
            recentErrorCode = "eval_error"
            recentErrorMessage = "JS runtime stats eval failed (\(trigger)): \(desc)"
            Self.logger.warning("JS runtime stats read failed (trigger=\(trigger, privacy: .public)): \(desc, privacy: .public)")
        } else if let dict = rawResult.flatMap(WebSharedJSON.decodeDict(from:)) {
            func copyInts(_ src: [String: Any]?, _ mapping: [(String, String)]) {
                guard let src else { return }
                for (k, outK) in mapping { if let v = WebSharedJSON.intValue(src[k]) { meta[outK] = "\(v)" } }
            }
            if let p = dict["purifier"] as? [String: Any] {
                copyInts(p, [
                    ("totalRuns", "purifier_runs"), ("fullScans", "purifier_full_scans"),
                    ("incrementalScans", "purifier_inc_scans"), ("observerCallbacks", "purifier_obs_callbacks"),
                    ("pausedSwipersCount", "purifier_paused_swipers"),
                    ("clutterMarked", "purifier_clutter_marked"), ("aiCorrectMarked", "purifier_ai_correct_marked"),
                    ("modalsHidden", "purifier_modals_hidden"), ("tabsAutoSwitched", "purifier_tabs_auto_switched"),
                ])
                if let v = WebSharedJSON.doubleValue(p["totalRunMs"]) { meta["purifier_total_ms"] = String(format: "%.2f", v) }
                if let errs = WebSharedJSON.intValue(p["errors"]) {
                    meta["purifier_errors"] = "\(errs)"
                    if errs > 0 {
                        let lastErr = ObsSanitizer.sanitizeText((p["lastError"] as? String) ?? "", maxLength: 120)
                        if !lastErr.isEmpty { meta["purifier_last_error"] = lastErr }
                        KoolearnPurifier.logPurifierScriptError("trigger=\(trigger) errors=\(errs) last=\(lastErr)")
                        recentErrorCode = "purifier_errors"
                        let detail = lastErr.isEmpty ? "count=\(errs)" : "\(lastErr) (count=\(errs))"
                        recentErrorMessage = "Purifier runtime errors (\(trigger)): \(detail)"
                    }
                }
            }
            let pruneErrors = WebSharedJSON.stringArray(dict["prune_errors"])
                .map { ObsSanitizer.sanitizeText($0, maxLength: 120) }
                .filter { !$0.isEmpty }
            if !pruneErrors.isEmpty {
                let joined = ObsSanitizer.sanitizeText(pruneErrors.joined(separator: "; "), maxLength: 240)
                meta["prune_errors"] = joined
                Self.logger.warning("JS cache prune reported errors (trigger=\(trigger, privacy: .public)): \(joined, privacy: .public)")
                recentErrorCode = "prune_errors"
                recentErrorMessage = "JS cache prune errors (\(trigger)): \(joined)"
            }
            copyInts(dict["cache_before"] as? [String: Any], [
                ("ringCount", "cache_ring_before"), ("pinnedEntryCount", "cache_pinned_before"), ("totalApproxBytes", "cache_bytes_before"),
            ])
            copyInts(dict["cache_after"] as? [String: Any], [
                ("ringCount", "cache_ring_after"), ("pinnedEntryCount", "cache_pinned_after"), ("totalApproxBytes", "cache_bytes_after"),
            ])
            copyInts(dict["dom_observer"] as? [String: Any], [
                ("bodySubtreeSubscribers", "dom_obs_body_subs"), ("bodyPortalSubscribers", "dom_obs_portal_subs"), ("containerTargets", "dom_obs_containers"),
            ])
        } else {
            let reason: String
            if let rawResult {
                if rawResult is NSNull {
                    reason = "empty_result"
                } else if let str = rawResult as? String, str.webTrimmed.isEmpty {
                    reason = "empty_result"
                } else {
                    reason = "invalid_json"
                }
            } else {
                reason = "empty_result"
            }
            meta["parse_error"] = reason
            recentErrorCode = "parse_error"
            recentErrorMessage = "JS runtime stats parse failed (\(trigger)): \(reason)"
            Self.logger.warning("JS runtime stats parse failed (trigger=\(trigger, privacy: .public)): \(reason, privacy: .public)")
        }
        guard meta.count > 2 else { return }
        recordWebHealthEvent(
            entityType: "js_runtime", entityId: trigger, url: url, meta: meta,
            recentErrorCode: recentErrorCode, recentErrorMessage: recentErrorMessage
        )
    }

    private static func shortRouteHashHex(_ input: String) -> String {
        String(CaptureCanonicalIdentity.fnv1a64Hex(input).suffix(8))
    }

    private func resolveAttemptGroupID(explicit: String?, for url: URL?) -> String? {
        let routeKey = Self.canonicalPrefetchRouteKey(for: url)
        if let clean = explicit?.webTrimmed, !clean.isEmpty {
            let safe = ObsSanitizer.sanitizeText(clean, maxLength: 96)
            if !routeKey.isEmpty {
                lastAttemptGroupByRoute = (navigationGeneration, routeKey, safe)
            }
            return safe
        }
        guard !routeKey.isEmpty else { return nil }
        if let cached = lastAttemptGroupByRoute, cached.gen == navigationGeneration && cached.routeKey == routeKey {
            return cached.groupID
        }
        let generated = "swift_ag_\(navigationGeneration)_\(Self.shortRouteHashHex(routeKey))"
        lastAttemptGroupByRoute = (navigationGeneration, routeKey, generated)
        return generated
    }

    private func recordFailureRun(
        runId: String = UUID().uuidString.lowercased(), sourceUrl: String, pageKind: String = "unknown",
        fp: String? = nil, outcome: ObsCaptureOutcome, parseMs: Double = 0,
        payloadBytes: Int = 0, code: String? = nil, detail: String? = nil, qualityJSON: String? = nil,
        anomaliesJSON: String? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil,
        rawData: Data? = nil, rawTitle: String = "", rawSkillHint: String = "unknown", dedupKey: String? = nil,
        attemptGroupID: String? = nil, parseSource: String? = nil, rawCaptureID: Int64? = nil
    ) {
        guard let recorder = observabilityRecorder else { return }
        let trimmedFp = fp?.webTrimmed
        let fpOpt = (trimmedFp?.isEmpty == false) ? trimmedFp : nil
        let makeDraft: @Sendable (Int64?) -> ObsCaptureRunDraft = { rawId in
            ObsCaptureRunDraft(
                runId: runId, sourceUrl: sourceUrl, pageKind: pageKind, captureFingerprint: fpOpt,
                outcome: outcome, parseMs: parseMs, payloadBytes: payloadBytes,
                errorCode: code, errorDetail: detail, rawCaptureId: rawId ?? rawCaptureID, qualityJSON: qualityJSON,
                anomaliesJSON: anomaliesJSON, richnessAfter: richnessAfter, metaJSON: metaJSON,
                attemptGroupID: attemptGroupID, parseSource: parseSource
            )
        }
        var shouldPersistRaw = (rawCaptureID == nil && databaseManager != nil && rawData != nil)
        if shouldPersistRaw, let dedupKey, !dedupKey.isEmpty {
            if persistedFailureRawKeys.contains(dedupKey) {
                shouldPersistRaw = false
            } else {
                if persistedFailureRawKeys.count >= 64 { persistedFailureRawKeys.removeAll() }
                persistedFailureRawKeys.insert(dedupKey)
            }
        }
        if shouldPersistRaw, let db = databaseManager, let rawData {
            Task.detached(priority: .utility) {
                let snap = RawSnapshotDraft(
                    sourceUrl: sourceUrl, pageTitle: rawTitle, skillHint: rawSkillHint,
                    payloadJson: KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: rawData), status: .failed
                )
                recorder.recordCaptureRun(makeDraft(try? db.saveRawSnapshot(snap)))
            }
        } else { recorder.recordCaptureRun(makeDraft(rawCaptureID)) }
    }

    private func recordContextFailure(
        _ ctx: CaptureRunContext, outcome: ObsCaptureOutcome, fp: String?, code: String?, detail: String?,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil, richnessAfter: Int? = nil,
        rawData: Data? = nil, title: String = "", skillHint: String = "unknown", dedupKey: String? = nil
    ) {
        recordFailureRun(
            runId: ctx.runId, sourceUrl: ctx.sourceUrl, pageKind: ctx.pageKind, fp: fp, outcome: outcome,
            parseMs: ctx.parseMs, payloadBytes: ctx.payloadBytes, code: code,
            detail: detail, qualityJSON: qualityJSON, anomaliesJSON: anomaliesJSON,
            richnessAfter: richnessAfter, metaJSON: ctx.makeMetaJSON(), rawData: rawData,
            rawTitle: title, rawSkillHint: skillHint, dedupKey: dedupKey,
            attemptGroupID: ctx.attemptGroupID, parseSource: ctx.parseSource,
            rawCaptureID: ctx.prePersistedRawCaptureID
        )
    }

    @discardableResult
    private func recordInvalidJSONFailureIfNeeded(
        parseResult: CaptureParseResult, context: CaptureRunContext, fp: String, payloadData: Data,
        dedupKey: String? = nil, persistRaw: Bool = true
    ) -> Bool {
        guard parseResult.errorCode == "invalid_json" || parseResult.errorCode == "invalid_json_root" else { return false }
        let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(audit: nil, parseDiagnostics: parseResult.diagnostics)
        recordContextFailure(
            context, outcome: .parseError, fp: fp, code: parseResult.errorCode,
            detail: parseResult.errorDetail, anomaliesJSON: anomalies,
            rawData: persistRaw ? payloadData : nil, dedupKey: dedupKey
        )
        return true
    }

    private func recordCancelledCaptureRun(meta: ActiveAutoCaptureRunMeta, reason: String) {
        _ = meta.traceSpan?.end(status: .cancelled, attributes: ["reason": reason])
        var metaDict: [String: String] = ["trigger_source": meta.triggerSource]
        if let traceFields = meta.traceSpan?.context.metaFields() {
            for (k, v) in traceFields { metaDict[k] = v }
        }
        recordFailureRun(
            runId: meta.runId, sourceUrl: meta.sourceUrl, fp: meta.fingerprint, outcome: .cancelledSuperseded,
            payloadBytes: meta.payloadBytes, code: reason, detail: "Auto-capture parse task cancelled (\(reason)).",
            metaJSON: ObsCompactJSON.encodeDictionary(metaDict), attemptGroupID: meta.attemptGroupID
        )
    }

    private func notifyIncompleteIfNeeded(_ fingerprint: String) {
        if !fingerprint.isEmpty { notifyAutoCaptureResult(fingerprint: fingerprint, status: "incomplete") }
    }

    private static func captureFingerprint(for draft: CaptureDraft, fallback: String) -> String {
        let raw: String
        switch draft {
        case .objectiveTest(let o): raw = o.captureFingerprint
        case .writing(let w): raw = w.captureFingerprint
        case .speaking(let s): raw = s.captureFingerprint
        case .snapshot: return fallback
        }
        let trimmed = raw.webTrimmed
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func cancelAutoCaptureParseTask(forKey key: String, notifyIncomplete: Bool, reason: String = "cancelled") {
        let meta = activeAutoCaptureParseMeta.removeValue(forKey: key)
        guard let task = activeAutoCaptureParseTasks.removeValue(forKey: key) else { return }
        task.cancel()
        if let meta { recordCancelledCaptureRun(meta: meta, reason: reason) }
        let notifyFp = meta?.fingerprint ?? ""
        if notifyIncomplete {
            let target = !notifyFp.isEmpty ? notifyFp : (key.hasPrefix("__anonymous:") ? "" : key)
            if !target.isEmpty { notifyAutoCaptureResult(fingerprint: target, status: "incomplete") }
        }
    }

    private func cancelAllAutoCaptureParseTasks(notifyIncomplete: Bool, reason: String = "cancelled") {
        for key in Array(activeAutoCaptureParseTasks.keys) {
            cancelAutoCaptureParseTask(forKey: key, notifyIncomplete: notifyIncomplete, reason: reason)
        }
        for (id, task) in pendingAutoCaptureEncodeTasks {
            task.cancel()
            teardownBox.removeTask(id: id)
        }
        pendingAutoCaptureEncodeTasks.removeAll()
        latestCommittedAutoCaptureGenerationByKey.removeAll()
    }

    private func parseAutoCaptureFailureEvent(from body: Any) -> AutoCaptureFailureEvent? {
        if let str = body as? String, !(str.utf8.count < 8192 && str.contains("\"autoCaptureFailed\"")) { return nil }
        guard let dict = WebSharedJSON.decodeDict(from: body), (dict["event"] as? String) == "autoCaptureFailed" else { return nil }
        func str(_ key: String) -> String { (dict[key] as? String)?.webTrimmed ?? "" }
        let diagnostics: [String: Int] = (dict["diagnostics"] as? [String: Any])?.reduce(into: [:]) { acc, pair in
            if let count = WebSharedJSON.intValue(pair.value), count > 0 { acc[pair.key] = count }
        } ?? [:]
        let reason = str("reason")
        let url = str("url")
        let rawGroup = str("attempt_group_id")
        let attemptGroupID = rawGroup.isEmpty ? nil : ObsSanitizer.sanitizeText(rawGroup, maxLength: 96)
        let routeToDispatchMs = WebSharedJSON.doubleValue(dict["route_to_dispatch_ms"]).map { max(0, $0) }
        let recentErrors = KoolearnCaptureParser.parseBridgeRecentErrors(from: dict["recent_errors"])
        return AutoCaptureFailureEvent(
            reason: reason.isEmpty ? "incomplete_exhausted" : reason,
            url: url.isEmpty ? (currentURL?.absoluteString ?? "") : url,
            pageKind: str("pageKind"), fingerprint: str("fingerprint"),
            retries: max(0, WebSharedJSON.intValue(dict["retries"]) ?? 0),
            triggerSource: str("trigger_source"), bridgeDiagnostics: diagnostics, detail: str("detail"),
            attemptGroupID: attemptGroupID, routeToDispatchMs: routeToDispatchMs, recentErrors: recentErrors
        )
    }

    private static func extractQuotedJSONString(using regex: NSRegularExpression?, from jsonString: String, maxPrefix: Int = 512) -> String {
        let prefix = String(jsonString.prefix(maxPrefix))
        guard let regex,
              let match = regex.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)),
              match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: prefix) else { return "" }
        let quoted = String(prefix[range])
        if let data = quoted.data(using: .utf8),
           let decoded = try? WebSharedJSON.decoder.decode(String.self, from: data) {
            return decoded.webTrimmed
        }
        return String(quoted.dropFirst().dropLast()).webTrimmed
    }

    private static func extractExplicitSourceFingerprint(from jsonString: String) -> String {
        extractQuotedJSONString(using: explicitFingerprintRegex, from: jsonString, maxPrefix: 512)
    }

    private static func extractExplicitAttemptGroupID(from jsonString: String) -> String? {
        let raw = extractQuotedJSONString(using: explicitAttemptGroupRegex, from: jsonString, maxPrefix: 1024)
        return raw.isEmpty ? nil : ObsSanitizer.sanitizeText(raw, maxLength: 96)
    }

    private func handleAutoCaptureFailure(_ event: AutoCaptureFailureEvent) {
        let resolvedURL = URL(string: event.url) ?? currentURL
        let routeKey = Self.canonicalPrefetchRouteKey(for: resolvedURL)
        let resolvedAttemptGroupID = resolveAttemptGroupID(explicit: event.attemptGroupID, for: resolvedURL)
        let cachedRaw: Data? = {
            if let last = lastAutoCapturePayloadForFailure,
               (!event.fingerprint.isEmpty && last.fingerprint == event.fingerprint)
                || (!routeKey.isEmpty && last.routeKey == routeKey),
               let cachedData = last.payload.data { return cachedData }
            var dict: [String: Any] = [
                "event": "autoCaptureFailed", "reason": event.reason, "url": event.url,
                "pageKind": event.pageKind, "fingerprint": event.fingerprint, "retries": event.retries,
            ]
            if let resolvedAttemptGroupID { dict["attempt_group_id"] = resolvedAttemptGroupID }
            if let routeMs = event.routeToDispatchMs { dict["route_to_dispatch_ms"] = routeMs }
            if !event.triggerSource.isEmpty { dict["trigger_source"] = event.triggerSource }
            if !event.bridgeDiagnostics.isEmpty { dict["diagnostics"] = event.bridgeDiagnostics }
            if !event.recentErrors.isEmpty { dict["recent_errors"] = event.recentErrors.map { ["stage": $0.stage, "name": $0.name, "msg": $0.msg] } }
            if !event.detail.isEmpty { dict["detail"] = event.detail }
            return try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        }()
        var meta: [String: String] = ["failure_reason": event.reason]
        if let routeMs = event.routeToDispatchMs { meta["route_to_dispatch_ms"] = String(format: "%.2f", routeMs) }
        if !event.triggerSource.isEmpty { meta["trigger_source"] = event.triggerSource }
        if !event.detail.isEmpty { meta["error_detail"] = ObsSanitizer.sanitizeText(event.detail, maxLength: 160) }
        if !event.recentErrors.isEmpty, let encoded = ObsCompactJSON.encode(event.recentErrors) { meta["recent_bridge_errors"] = encoded }
        for (k, v) in event.bridgeDiagnostics where v > 0 { meta["bridge_\(k)"] = "\(v)" }
        let anomaly = CaptureQualityAnomaly(
            code: event.reason, severity: "error",
            message: "Auto-capture failed on route (\(event.reason), retries=\(event.retries))\(event.detail.isEmpty ? "" : ": \(event.detail)")."
        )
        let pageKind = event.pageKind.isEmpty ? "unknown" : event.pageKind
        recordFailureRun(
            sourceUrl: event.url, pageKind: pageKind, fp: event.fingerprint, outcome: .incomplete,
            payloadBytes: cachedRaw?.count ?? 0, code: event.reason, detail: anomaly.message,
            anomaliesJSON: ObsCompactJSON.encode([anomaly]), metaJSON: ObsCompactJSON.encodeDictionary(meta),
            rawData: cachedRaw, rawSkillHint: pageKind, dedupKey: "fail|\(routeKey)|\(event.fingerprint)|\(event.reason)",
            attemptGroupID: resolvedAttemptGroupID
        )
        var enriched = event
        if enriched.attemptGroupID == nil { enriched.attemptGroupID = resolvedAttemptGroupID }
        onAutoCaptureFailed?(enriched)
    }

    private func recordAutoCaptureDecodeFailure(
        runId: String, sourceUrl: String, code: String, detail: String,
        fp: String = "", attemptGroupID: String? = nil, raw: String? = nil
    ) {
        let anomalies = ObsCompactJSON.encode([CaptureQualityAnomaly(code: code, severity: "error", message: detail)])
        let resolvedGroup = resolveAttemptGroupID(explicit: attemptGroupID, for: URL(string: sourceUrl) ?? currentURL)
        recordFailureRun(
            runId: runId, sourceUrl: sourceUrl, fp: fp, outcome: .parseError,
            code: code, detail: detail, anomaliesJSON: anomalies, metaJSON: nil,
            rawData: raw?.data(using: .utf8), attemptGroupID: resolvedGroup
        )
        notifyIncompleteIfNeeded(fp)
    }

    private func prepareAutoCaptureMessage(
        _ body: Any, runId: String, sourceUrl: String
    ) -> PreparedAutoCaptureMessage? {
        if let str = body as? String {
            return PreparedAutoCaptureMessage(
                payload: .jsonString(str),
                estimatedBytes: str.utf8.count,
                fingerprint: Self.extractExplicitSourceFingerprint(from: str),
                attemptGroupID: Self.extractExplicitAttemptGroupID(from: str),
                cachedForFailure: .utf8String(str)
            )
        }
        guard let dict = body as? [String: Any] else {
            recordAutoCaptureDecodeFailure(
                runId: runId, sourceUrl: sourceUrl,
                code: "ipc_unsupported_body_type",
                detail: "Auto-capture bridge message body has unsupported type: \(type(of: body))."
            )
            return nil
        }
        let fp = (dict["source_fingerprint"] as? String)?.webTrimmed ?? ""
        let rawGroup = ((dict["bridge_telemetry"] as? [String: Any])?["attempt_group_id"] as? String)?.webTrimmed
            ?? (dict["attempt_group_id"] as? String)?.webTrimmed
        let attemptGroupID = (rawGroup?.isEmpty == false) ? rawGroup : nil
        return PreparedAutoCaptureMessage(
            payload: .dictionary(SendableAutoCaptureDictionary(value: dict)),
            estimatedBytes: 0,
            fingerprint: fp,
            attemptGroupID: attemptGroupID,
            cachedForFailure: .dictionary(dict)
        )
    }

    private enum AutoCaptureEncodeResult: Sendable {
        case encoded(payloadData: Data, encodedOffMainThread: Bool)
        case failed(code: String, detail: String, raw: String?, encodedOffMainThread: Bool)
    }

    nonisolated private static func encodeAutoCapturePayload(
        _ payload: AutoCaptureMessagePayload
    ) -> AutoCaptureEncodeResult? {
        guard !Task.isCancelled else { return nil }
        let encodedOffMainThread = !Thread.isMainThread
        switch payload {
        case .jsonString(let str):
            guard let data = str.data(using: .utf8) else {
                return .failed(
                    code: "ipc_invalid_utf8_string",
                    detail: "Auto-capture bridge string could not be encoded as UTF-8.",
                    raw: nil,
                    encodedOffMainThread: encodedOffMainThread
                )
            }
            return .encoded(payloadData: data, encodedOffMainThread: encodedOffMainThread)
        case .dictionary(let box):
            let dict = box.value
            guard JSONSerialization.isValidJSONObject(dict) else {
                return .failed(
                    code: "ipc_invalid_json_object",
                    detail: "Auto-capture bridge dictionary is not a valid JSON object.",
                    raw: #"{"error":"invalid_json_object"}"#,
                    encodedOffMainThread: encodedOffMainThread
                )
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: dict)
                return .encoded(payloadData: data, encodedOffMainThread: encodedOffMainThread)
            } catch {
                return .failed(
                    code: "ipc_envelope_serialization_failed",
                    detail: "Auto-capture bridge JSON serialization failed: \(error.localizedDescription)",
                    raw: #"{"error":"ipc_serialization_failed"}"#,
                    encodedOffMainThread: encodedOffMainThread
                )
            }
        }
    }

    nonisolated private static func parseAutoCapturePayloadData(
        _ payloadData: Data,
        encodedOffMainThread: Bool,
        observabilityRecorder: ObservabilityRecorder?,
        trace: ObsTraceContext?,
        runId: String
    ) -> AutoCaptureWorkerResult? {
        guard !Task.isCancelled else { return nil }
        let auditedOffMainThread = !Thread.isMainThread
        let parseResult = KoolearnCaptureParser.parseWithDiagnostics(
            payloadData: payloadData, observabilityRecorder: observabilityRecorder, trace: trace, runId: runId
        )
        guard !Task.isCancelled else { return nil }
        return .parsed(
            payloadData: payloadData,
            parseResult: parseResult,
            encodedOffMainThread: encodedOffMainThread,
            auditedOffMainThread: auditedOffMainThread
        )
    }

    nonisolated private static func encodeAndParseAutoCapturePayload(
        _ payload: AutoCaptureMessagePayload,
        observabilityRecorder: ObservabilityRecorder?,
        trace: ObsTraceContext?,
        runId: String
    ) -> AutoCaptureWorkerResult? {
        guard let encoded = encodeAutoCapturePayload(payload) else { return nil }
        switch encoded {
        case .failed(let code, let detail, let raw, let encodedOffMainThread):
            return .encodeFailed(
                code: code, detail: detail, raw: raw, encodedOffMainThread: encodedOffMainThread
            )
        case .encoded(let payloadData, let encodedOffMainThread):
            return parseAutoCapturePayloadData(
                payloadData,
                encodedOffMainThread: encodedOffMainThread,
                observabilityRecorder: observabilityRecorder,
                trace: trace,
                runId: runId
            )
        }
    }

    private func finishAutoCaptureWorkerTask(
        taskId: UUID,
        taskKey: String,
        generation: UInt64,
        runId: String,
        fallbackSourceUrl: String,
        currentRouteKey: String,
        explicitFingerprint: String,
        explicitAttemptGroupID: String?,
        provisionalAttemptGroupID: String?,
        estimatedBytes: Int,
        cachedForFailure: CachedAutoCapturePayload,
        traceSpan: ObsActiveSpan?,
        workerResult: AutoCaptureWorkerResult?
    ) {
        teardownBox.removeTask(id: taskId)
        let isCurrent = (activeAutoCaptureParseMeta[taskKey]?.generation == generation)
        let activeMeta: ActiveAutoCaptureRunMeta? = isCurrent ? {
            activeAutoCaptureParseTasks.removeValue(forKey: taskKey)
            return activeAutoCaptureParseMeta.removeValue(forKey: taskKey)
        }() : nil
        let parsedOuter: String
        if case .parsed(_, let parseResult, _, _) = workerResult {
            parsedOuter = parseResult.outerFingerprint
        } else {
            parsedOuter = ""
        }
        let resolvedOuterFp = parsedOuter.isEmpty ? explicitFingerprint : parsedOuter
        if Task.isCancelled || !isCurrent {
            if isCurrent {
                if let activeMeta { recordCancelledCaptureRun(meta: activeMeta, reason: "cancelled") }
                notifyIncompleteIfNeeded(resolvedOuterFp)
            }
            return
        }
        let effectiveSpan = activeMeta?.traceSpan ?? traceSpan
        guard let workerResult else {
            _ = effectiveSpan?.end(status: .error, attributes: ["error_code": "parse_worker_empty_result"])
            let traceMetaJSON = effectiveSpan.flatMap { ObsCompactJSON.encodeDictionary($0.context.metaFields()) }
            let fallbackRawData = cachedForFailure.data
            recordFailureRun(
                runId: runId, sourceUrl: fallbackSourceUrl, fp: resolvedOuterFp, outcome: .parseError,
                payloadBytes: fallbackRawData?.count ?? estimatedBytes, code: "parse_worker_empty_result",
                detail: "Auto-capture parse worker returned no result.", metaJSON: traceMetaJSON,
                rawData: fallbackRawData, dedupKey: "parse|\(currentRouteKey)|\(resolvedOuterFp)|empty",
                attemptGroupID: provisionalAttemptGroupID
            )
            return notifyIncompleteIfNeeded(resolvedOuterFp)
        }
        switch workerResult {
        case .encodeFailed(let code, let detail, let raw, let encodedOffMainThread):
            onAutoCaptureWorkerMetricsForTesting?(AutoCaptureWorkerThreadMetrics(
                encodedOffMainThread: encodedOffMainThread,
                auditedOffMainThread: false,
                usedPrecomputedIdentity: false,
                usedPrecomputedAudit: false
            ))
            recordAutoCaptureDecodeFailure(
                runId: runId, sourceUrl: fallbackSourceUrl, code: code, detail: detail,
                fp: explicitFingerprint, attemptGroupID: explicitAttemptGroupID, raw: raw
            )
            _ = effectiveSpan?.end(status: .error, attributes: ["error_code": "ipc_decode_failed"])
        case .parsed(let payloadData, let parseResult, let encodedOffMainThread, let auditedOffMainThread):
            onAutoCaptureWorkerMetricsForTesting?(AutoCaptureWorkerThreadMetrics(
                encodedOffMainThread: encodedOffMainThread,
                auditedOffMainThread: auditedOffMainThread,
                usedPrecomputedIdentity: parseResult.canonicalIdentity != nil,
                usedPrecomputedAudit: parseResult.qualityAudit != nil
            ))
            completeAutoCaptureParse(
                parseResult: parseResult, runId: runId, fallbackSourceUrl: fallbackSourceUrl,
                resolvedOuterFp: resolvedOuterFp, payloadData: payloadData, traceSpan: effectiveSpan
            )
        }
    }

    private func handleAutoCaptureMessage(_ body: Any) {
        if let failureEvent = parseAutoCaptureFailureEvent(from: body) { return handleAutoCaptureFailure(failureEvent) }
        let runId = UUID().uuidString.lowercased()
        let fallbackSourceUrl = currentURL?.absoluteString ?? ""
        let traceSpan = observabilityRecorder?.startTrace(
            name: "auto_capture", kind: .captureStage, attributes: ["trigger": "auto_capture", "run_id": runId],
            persistPerfSample: false
        )
        guard let prepared = prepareAutoCaptureMessage(body, runId: runId, sourceUrl: fallbackSourceUrl) else {
            _ = traceSpan?.end(status: .error, attributes: ["error_code": "ipc_decode_failed"])
            return
        }
        let explicitFingerprint = prepared.fingerprint
        let explicitAttemptGroupID = prepared.attemptGroupID
        let currentRouteKey = Self.canonicalPrefetchRouteKey(for: currentURL)
        let provisionalAttemptGroupID = resolveAttemptGroupID(explicit: explicitAttemptGroupID, for: currentURL)
        autoCaptureParseGeneration &+= 1
        let generation = autoCaptureParseGeneration
        let taskKey = Self.preParseTaskKey(forExplicitFingerprint: explicitFingerprint, generation: generation)
        let recorder = observabilityRecorder
        let traceCtx = traceSpan?.context
        let workerPayload = prepared.payload

        if case .dictionary = workerPayload {
            let encodeTaskId = UUID()
            let encodeTask = Task { [weak self] in
                let encodeResult: AutoCaptureEncodeResult? = await Task.detached(priority: .userInitiated) {
                    Self.encodeAutoCapturePayload(workerPayload)
                }.value
                guard let self else { return }
                self.pendingAutoCaptureEncodeTasks.removeValue(forKey: encodeTaskId)
                self.teardownBox.removeTask(id: encodeTaskId)
                if Task.isCancelled {
                    _ = traceSpan?.end(status: .cancelled, attributes: ["reason": "cancelled"])
                    return
                }
                guard let encodeResult else {
                    _ = traceSpan?.end(status: .error, attributes: ["error_code": "parse_worker_empty_result"])
                    return
                }
                switch encodeResult {
                case .failed(let code, let detail, let raw, let encodedOffMainThread):
                    self.onAutoCaptureWorkerMetricsForTesting?(AutoCaptureWorkerThreadMetrics(
                        encodedOffMainThread: encodedOffMainThread,
                        auditedOffMainThread: false,
                        usedPrecomputedIdentity: false,
                        usedPrecomputedAudit: false
                    ))
                    self.recordAutoCaptureDecodeFailure(
                        runId: runId, sourceUrl: fallbackSourceUrl, code: code, detail: detail,
                        fp: explicitFingerprint, attemptGroupID: explicitAttemptGroupID, raw: raw
                    )
                    _ = traceSpan?.end(status: .error, attributes: ["error_code": "ipc_decode_failed"])
                case .encoded(let payloadData, let encodedOffMainThread):
                    if let latestCommitted = self.latestCommittedAutoCaptureGenerationByKey[taskKey],
                       latestCommitted > generation {
                        let supersededMeta: ActiveAutoCaptureRunMeta = (
                            generation, runId, fallbackSourceUrl, explicitFingerprint, payloadData.count, "auto_capture",
                            provisionalAttemptGroupID, traceSpan
                        )
                        self.recordCancelledCaptureRun(meta: supersededMeta, reason: "superseded_by_newer_payload")
                        return
                    }
                    self.latestCommittedAutoCaptureGenerationByKey[taskKey] = generation
                    self.lastAutoCapturePayloadForFailure = (currentRouteKey, explicitFingerprint, .data(payloadData))
                    self.cancelAutoCaptureParseTask(forKey: taskKey, notifyIncomplete: false, reason: "superseded_by_newer_payload")
                    self.activeAutoCaptureParseMeta[taskKey] = (
                        generation, runId, fallbackSourceUrl, explicitFingerprint, payloadData.count, "auto_capture",
                        provisionalAttemptGroupID, traceSpan
                    )
                    let parseTaskId = UUID()
                    let parseTask = Task { [weak self] in
                        let workerResult: AutoCaptureWorkerResult? = await Task.detached(priority: .userInitiated) {
                            Self.parseAutoCapturePayloadData(
                                payloadData,
                                encodedOffMainThread: encodedOffMainThread,
                                observabilityRecorder: recorder,
                                trace: traceCtx,
                                runId: runId
                            )
                        }.value
                        guard let self else { return }
                        self.finishAutoCaptureWorkerTask(
                            taskId: parseTaskId, taskKey: taskKey, generation: generation,
                            runId: runId, fallbackSourceUrl: fallbackSourceUrl, currentRouteKey: currentRouteKey,
                            explicitFingerprint: explicitFingerprint, explicitAttemptGroupID: explicitAttemptGroupID,
                            provisionalAttemptGroupID: provisionalAttemptGroupID,
                            estimatedBytes: payloadData.count, cachedForFailure: .data(payloadData),
                            traceSpan: traceSpan, workerResult: workerResult
                        )
                    }
                    self.activeAutoCaptureParseTasks[taskKey] = parseTask
                    self.teardownBox.insertTask(parseTask, id: parseTaskId)
                }
            }
            pendingAutoCaptureEncodeTasks[encodeTaskId] = encodeTask
            teardownBox.insertTask(encodeTask, id: encodeTaskId)
            return
        }

        latestCommittedAutoCaptureGenerationByKey[taskKey] = generation
        lastAutoCapturePayloadForFailure = (currentRouteKey, explicitFingerprint, prepared.cachedForFailure)
        cancelAutoCaptureParseTask(forKey: taskKey, notifyIncomplete: false, reason: "superseded_by_newer_payload")
        activeAutoCaptureParseMeta[taskKey] = (
            generation, runId, fallbackSourceUrl, explicitFingerprint, prepared.estimatedBytes, "auto_capture",
            provisionalAttemptGroupID, traceSpan
        )
        let taskId = UUID()
        let task = Task { [weak self] in
            let workerResult: AutoCaptureWorkerResult? = await Task.detached(priority: .userInitiated) {
                Self.encodeAndParseAutoCapturePayload(
                    workerPayload, observabilityRecorder: recorder, trace: traceCtx, runId: runId
                )
            }.value
            guard let self else { return }
            self.finishAutoCaptureWorkerTask(
                taskId: taskId, taskKey: taskKey, generation: generation,
                runId: runId, fallbackSourceUrl: fallbackSourceUrl, currentRouteKey: currentRouteKey,
                explicitFingerprint: explicitFingerprint, explicitAttemptGroupID: explicitAttemptGroupID,
                provisionalAttemptGroupID: provisionalAttemptGroupID,
                estimatedBytes: prepared.estimatedBytes, cachedForFailure: prepared.cachedForFailure,
                traceSpan: traceSpan, workerResult: workerResult
            )
        }
        activeAutoCaptureParseTasks[taskKey] = task
        teardownBox.insertTask(task, id: taskId)
    }

    private func completeAutoCaptureParse(
        parseResult: CaptureParseResult, runId: String, fallbackSourceUrl: String, resolvedOuterFp: String,
        payloadData: Data, traceSpan: ObsActiveSpan? = nil
    ) {
        let resolvedSourceUrl = parseResult.sourceUrl.isEmpty ? fallbackSourceUrl : parseResult.sourceUrl
        let resolvedURL = URL(string: resolvedSourceUrl) ?? currentURL
        let routeKey = Self.canonicalPrefetchRouteKey(for: resolvedURL)
        let resolvedAttemptGroupID = resolveAttemptGroupID(
            explicit: parseResult.bridgeTelemetry?.attemptGroupID, for: resolvedURL
        )
        let resolvedFp = Self.captureFingerprint(for: parseResult.draft, fallback: resolvedOuterFp)
        lastAutoCapturePayloadForFailure = (routeKey, resolvedFp, .data(payloadData))
        let runContext = CaptureRunContext(
            runId: runId, sourceUrl: resolvedSourceUrl, fingerprint: resolvedFp,
            triggerSource: parseResult.bridgeTelemetry?.triggerSource ?? "auto_capture",
            payloadData: payloadData, parseResult: parseResult,
            attemptGroupIDFallback: resolvedAttemptGroupID, traceContext: traceSpan?.context
        )
        if let jsCaptureMs = parseResult.bridgeTelemetry?.jsCaptureMs {
            observabilityRecorder?.recordCaptureStage(
                stage: .bridgeExtract, durationMs: jsCaptureMs, runId: runId, pageKind: parseResult.pageKind,
                attemptGroupId: resolvedAttemptGroupID, trace: traceSpan?.context,
                extra: ["trigger_source": runContext.triggerSource]
            )
        }
        if recordInvalidJSONFailureIfNeeded(
            parseResult: parseResult, context: runContext, fp: resolvedOuterFp, payloadData: payloadData,
            dedupKey: "parse|\(routeKey)|\(resolvedOuterFp)|\(parseResult.errorCode ?? "invalid_json")"
        ) {
            _ = traceSpan?.end(status: .error, attributes: ["error_code": parseResult.errorCode ?? "invalid_json"])
            return notifyIncompleteIfNeeded(resolvedOuterFp)
        }
        let info: (
            title: String, skillHint: String, kindLabel: String, partCount: Int, questionCount: Int,
            partSet: Set<Int>, questionNumbers: Set<Int>, recordedSpeakingCount: Int, speakingQuestionKeys: Set<String>
        )
        switch parseResult.draft {
        case .objectiveTest(let o):
            let pSet = Set(o.items.map(\.part).filter { $0 > 0 })
            let qSet = Set(o.items.map(\.qNum).filter { $0 > 0 })
            info = (o.testName, o.skill.rawValue, "objective", pSet.count, o.items.count, pSet, qSet, 0, [])
        case .writing(let w):
            info = (w.testName, "writing", "writing", 1, 1, [], [], 0, [])
        case .speaking(let s):
            let pSet = Set(s.questions.map(\.part).filter { (1...3).contains($0) })
            let recKeys = Set(s.questions.filter(\.hasUserAudio).map(\.normalizedMergeKey))
            let allKeys = recKeys.isEmpty ? Set(s.questions.map(\.normalizedMergeKey)) : recKeys
            info = (s.topicTitle, "speaking", "speaking", pSet.count, s.questions.count, pSet, [], s.recordedQuestionCount, allKeys)
        case .snapshot(let snapshot):
            let audit = parseResult.qualityAudit ?? CaptureQualityAuditor.auditSnapshot(snapshot, richnessBefore: nil)
            let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(audit: audit, parseDiagnostics: parseResult.diagnostics)
            let code = parseResult.errorCode ?? "snapshot_fallback"
            recordContextFailure(
                runContext, outcome: .incomplete, fp: resolvedOuterFp, code: code,
                detail: parseResult.errorDetail ?? "Auto-capture downgraded to raw snapshot.",
                qualityJSON: audit.qualityJSON, anomaliesJSON: anomalies, richnessAfter: audit.richnessScore,
                rawData: payloadData, title: snapshot.pageTitle, skillHint: snapshot.skillHint,
                dedupKey: "snap|\(routeKey)|\(resolvedOuterFp)"
            )
            _ = traceSpan?.end(status: .error, attributes: ["error_code": code])
            return notifyIncompleteIfNeeded(resolvedOuterFp)
        }
        guard !resolvedFp.isEmpty else {
            let anomaly = CaptureQualityAnomaly(
                code: "empty_fingerprint", severity: "error",
                message: "Parsed \(info.kindLabel) auto-capture had an empty capture_fingerprint."
            )
            let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(
                audit: nil, parseDiagnostics: parseResult.diagnostics, extraAnomalies: [anomaly]
            )
            _ = traceSpan?.end(status: .error, attributes: ["error_code": "empty_fingerprint"])
            recordContextFailure(
                runContext, outcome: .parseError, fp: nil, code: "empty_fingerprint", detail: anomaly.message,
                anomaliesJSON: anomalies, rawData: payloadData, title: info.title, skillHint: info.skillHint,
                dedupKey: "emptyfp|\(routeKey)|\(info.skillHint)"
            )
            notifyIncompleteIfNeeded(resolvedOuterFp)
            if resolvedOuterFp.isEmpty && Self.isAutoCaptureResultURL(resolvedURL) {
                onAutoCaptureFailed?(AutoCaptureFailureEvent(
                    reason: "empty_fingerprint",
                    url: resolvedSourceUrl,
                    pageKind: runContext.pageKind,
                    fingerprint: "",
                    retries: 0,
                    triggerSource: runContext.triggerSource,
                    detail: anomaly.message,
                    attemptGroupID: resolvedAttemptGroupID
                ))
            }
            return
        }
        guard let handlerWithContext = onAutoCaptureDetectedWithContext else {
            let kindPart = info.kindLabel == "objective" ? "" : "\(info.kindLabel) "
            recordContextFailure(
                runContext, outcome: .incomplete, fp: resolvedFp, code: "no_auto_capture_handler",
                detail: "Auto-capture handler was not attached when \(kindPart)draft arrived."
            )
            _ = traceSpan?.end(status: .error, attributes: ["error_code": "no_auto_capture_handler"])
            return notifyAutoCaptureResult(fingerprint: resolvedFp, status: "incomplete")
        }
        let dedupSpan = observabilityRecorder?.startSpan(
            name: "capture_dedup_check", kind: .captureStage, parent: traceSpan?.context, persistPerfSample: false
        )
        let dedupStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let identity = parseResult.canonicalIdentity
            ?? CaptureCanonicalIdentity.compute(for: parseResult.draft, normalizeHost: WebSharedJSON.canonicalPracticeHost)
        let canonicalDedupKey = Self.canonicalDedupKey(for: identity, draft: parseResult.draft)
        let audit = parseResult.qualityAudit ?? CaptureQualityAuditor.audit(draft: parseResult.draft, richnessBefore: nil)
        let initialDigests: Set<String> = identity.contentDigest.isEmpty ? [] : [identity.contentDigest]
        let receipt = RecentAutoCaptureReceipt(
            canonicalKey: canonicalDedupKey,
            canonicalCompositeKey: identity.canonicalCompositeKey,
            authoritativeKey: identity.authoritativeRecordKey ?? "",
            fingerprint: resolvedFp,
            routeKey: routeKey,
            sourceEntityId: identity.sourceEntityId,
            contentDigest: identity.contentDigest,
            seenDigests: initialDigests,
            richnessScore: audit.richnessScore,
            richnessTier: audit.richnessTier,
            partCount: info.partCount,
            questionCount: info.questionCount,
            partSet: info.partSet,
            questionNumbers: info.questionNumbers,
            isWriting: info.kindLabel == "writing",
            isSpeaking: info.kindLabel == "speaking",
            recordedSpeakingCount: info.recordedSpeakingCount,
            speakingQuestionKeys: info.speakingQuestionKeys
        )
        let previousReceipt = canonicalDedupKey.isEmpty ? nil : recentAutoCaptureByCanonicalKey[canonicalDedupKey]
        let isSuppressedDuplicate: Bool
        let dedupOutcome: ObsDedupOutcome
        let dedupMatchKind: String
        let receiptToStore: RecentAutoCaptureReceipt
        if let prev = previousReceipt {
            let hasNewDigest = !receipt.contentDigest.isEmpty && !prev.seenDigests.contains(receipt.contentDigest)
            let isRicherOrChanged: Bool
            let isLowerQuality: Bool
            if receipt.isSpeaking {
                let hasNewSpeakingTurn = !receipt.speakingQuestionKeys.isEmpty
                    && !receipt.speakingQuestionKeys.isSubset(of: prev.speakingQuestionKeys)
                let hasNewParts = !receipt.partSet.isEmpty && !receipt.partSet.isSubset(of: prev.partSet)
                isLowerQuality = !hasNewSpeakingTurn && !hasNewParts && (
                    receipt.richnessScore < prev.richnessScore
                        || receipt.richnessTier < prev.richnessTier
                        || receipt.recordedSpeakingCount < prev.recordedSpeakingCount
                        || receipt.questionCount < prev.questionCount
                        || receipt.partCount < prev.partCount
                )
                isRicherOrChanged = !isLowerQuality && (
                    receipt.richnessScore > prev.richnessScore
                        || receipt.richnessTier > prev.richnessTier
                        || receipt.recordedSpeakingCount > prev.recordedSpeakingCount
                        || receipt.questionCount > prev.questionCount
                        || hasNewSpeakingTurn || hasNewParts || hasNewDigest
                )
            } else if receipt.isWriting {
                isLowerQuality = receipt.richnessTier < prev.richnessTier
                    || (!hasNewDigest && receipt.richnessScore < prev.richnessScore)
                isRicherOrChanged = !isLowerQuality && (
                    receipt.richnessScore > prev.richnessScore
                        || receipt.richnessTier > prev.richnessTier
                        || hasNewDigest
                )
            } else {
                let hasNewParts = !receipt.partSet.isEmpty && !receipt.partSet.isSubset(of: prev.partSet)
                let hasNewQuestions = !receipt.questionNumbers.isEmpty && !receipt.questionNumbers.isSubset(of: prev.questionNumbers)
                let isStrictSubset = !hasNewParts && !hasNewQuestions
                    && !receipt.questionNumbers.isEmpty && receipt.questionNumbers.count < prev.questionNumbers.count
                isLowerQuality = !hasNewParts && !hasNewQuestions && (
                    receipt.richnessScore < prev.richnessScore
                        || receipt.richnessTier < prev.richnessTier
                        || isStrictSubset
                        || receipt.partCount < prev.partCount
                        || receipt.questionCount < prev.questionCount
                )
                isRicherOrChanged = hasNewParts || hasNewQuestions
                    || receipt.richnessScore > prev.richnessScore
                    || receipt.richnessTier > prev.richnessTier
                    || receipt.partCount > prev.partCount
                    || receipt.questionCount > prev.questionCount
                    || (!isLowerQuality && hasNewDigest)
            }
            if !isRicherOrChanged {
                isSuppressedDuplicate = true
                dedupOutcome = isLowerQuality ? .rejectedLowerQuality : .skippedDuplicate
                dedupMatchKind = isLowerQuality ? "webview_lower_quality" : "webview_canonical_dedup"
                receiptToStore = prev
            } else {
                isSuppressedDuplicate = false
                dedupOutcome = .upgradedInPlace
                dedupMatchKind = "webview_canonical_upgrade"
                receiptToStore = prev.merged(with: receipt)
            }
        } else {
            isSuppressedDuplicate = false
            dedupOutcome = .newRecord
            dedupMatchKind = "webview_canonical_new"
            receiptToStore = receipt
        }
        let dedupCheckMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- dedupStartNs) / 1_000_000.0
        let dedupTrace = dedupSpan?.context ?? traceSpan?.context
        _ = dedupSpan?.end(
            status: isSuppressedDuplicate ? .skippedDuplicate : .ok,
            attributes: ["outcome": dedupOutcome.rawValue, "match_kind": dedupMatchKind]
        )
        observabilityRecorder?.recordCaptureDedup(
            outcome: dedupOutcome, pageKind: runContext.pageKind, fingerprint: resolvedFp,
            matchKind: dedupMatchKind, checkMs: dedupCheckMs, trace: dedupTrace,
            extra: canonicalDedupKey.isEmpty
                ? ["run_id": runContext.runId]
                : ["run_id": runContext.runId, "canonical_key": canonicalDedupKey]
        )
        if isSuppressedDuplicate {
            recordFailureRun(
                runId: runContext.runId, sourceUrl: runContext.sourceUrl, pageKind: runContext.pageKind,
                fp: resolvedFp, outcome: .skippedDuplicate, parseMs: runContext.parseMs,
                payloadBytes: runContext.payloadBytes, code: "webview_canonical_dedup",
                detail: "Skipped duplicate auto-capture matching canonical key \(canonicalDedupKey).",
                richnessAfter: receipt.richnessScore,
                metaJSON: runContext.makeMetaJSON(extra: ["skip_reason": "webview_canonical_dedup", "canonical_key": canonicalDedupKey]),
                attemptGroupID: runContext.attemptGroupID, parseSource: runContext.parseSource
            )
            _ = traceSpan?.end(
                status: .skippedDuplicate, attributes: ["page_kind": runContext.pageKind, "dedup_outcome": dedupOutcome.rawValue]
            )
            notifyAutoCaptureResult(fingerprint: resolvedFp, status: "accepted")
            if !resolvedOuterFp.isEmpty && resolvedOuterFp != resolvedFp {
                notifyAutoCaptureResult(fingerprint: resolvedOuterFp, status: "accepted")
            }
            return
        }
        if !canonicalDedupKey.isEmpty { recordRecentAutoCaptureReceipt(receiptToStore) }
        _ = traceSpan?.end(status: .ok, attributes: ["page_kind": runContext.pageKind, "dedup_outcome": dedupOutcome.rawValue])
        scheduleProactiveMediaClone(for: parseResult.draft, dwell: .zero)
        handlerWithContext(parseResult.draft, resolvedFp, runContext)
    }

    private func scheduleProactiveTask(dwell: Duration, work: @escaping @Sendable () async -> Void) {
        let taskId = UUID()
        let task = Task(priority: .utility) { [weak self] in
            defer {
                self?.activeProactivePrefetchTasks.removeValue(forKey: taskId)
                self?.teardownBox.removeTask(id: taskId)
            }
            if dwell > .zero { try? await Task.sleep(for: dwell, clock: .suspending) }
            guard !Task.isCancelled else { return }
            await work()
        }
        activeProactivePrefetchTasks[taskId] = task
        teardownBox.insertTask(task, id: taskId)
    }

    private func handleMediaDiscoveredMessage(_ body: Any) {
        guard let dict = WebSharedJSON.decodeDict(from: body),
              let rawItems = dict["urls"] as? [[String: Any]], !rawItems.isEmpty else { return }
        let sourceUrl = (dict["source_url"] as? String) ?? currentURL?.absoluteString ?? ""
        let items: [(url: String, kind: AttachmentKind)] = rawItems.compactMap { item in
            guard let url = item["url"] as? String, !url.webTrimmed.isEmpty else { return nil }
            let kind: AttachmentKind = ((item["kind"] as? String) ?? "image").lowercased() == "audio" ? .audio : .image
            if kind == .audio && KoolearnMediaDownloader.isExcludedSpeakingAudioURL(url) { return nil }
            return (url, kind)
        }
        guard !items.isEmpty else { return }
        let targetRouteKey = Self.canonicalPrefetchRouteKey(for: URL(string: sourceUrl) ?? currentURL)
        if !targetRouteKey.isEmpty && targetRouteKey != lastPrefetchRouteKey {
            cancelProactivePrefetchTasks()
            lastPrefetchRouteKey = targetRouteKey
        }
        let store = resolvedAttachmentStore()
        let recorder = observabilityRecorder
        scheduleProactiveTask(dwell: .milliseconds(1500)) {
            await KoolearnMediaDownloader.prefetchMedia(
                urls: items, sourceUrl: sourceUrl, attachmentStore: store, observabilityRecorder: recorder
            )
        }
    }

    private func scheduleProactiveMediaClone(for draft: CaptureDraft, dwell: Duration = .milliseconds(1500)) {
        let store = resolvedAttachmentStore()
        let recorder = observabilityRecorder
        scheduleProactiveTask(dwell: dwell) {
            await KoolearnMediaDownloader.prefetchMediaFromDraft(
                draft, attachmentStore: store, observabilityRecorder: recorder
            )
        }
    }

    private func cancelProactivePrefetchTasks() {
        for (id, task) in activeProactivePrefetchTasks {
            task.cancel()
            teardownBox.removeTask(id: id)
        }
        activeProactivePrefetchTasks.removeAll()
    }

    private func cancelProactivePrefetchIfRouteChanged(to url: URL?) {
        let nextKey = Self.canonicalPrefetchRouteKey(for: url)
        guard nextKey != lastPrefetchRouteKey else { return }
        cancelProactivePrefetchTasks()
        lastAutoCapturePayloadForFailure = nil
        lastPrefetchRouteKey = nextKey
    }

    private static func canonicalPrefetchRouteKey(for url: URL?) -> String {
        guard let url else { return "" }
        let canon = CaptureCanonicalIdentity.canonicalSourceURL(
            url.absoluteString, normalizeHost: WebSharedJSON.canonicalPracticeHost
        )
        guard var comps = URLComponents(string: canon.isEmpty ? url.absoluteString : canon) else {
            return canon.isEmpty ? url.absoluteString : canon
        }
        comps.fragment = nil
        let lowerPath = comps.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if lowerPath == "ielts/speak/answer" || (lowerPath.hasPrefix("ielts/speak/") && lowerPath.hasSuffix(".html")),
           let items = comps.queryItems {
            let volatile: Set<String> = ["questionno", "test", "test2", "tab"]
            let filtered = items.filter { !volatile.contains($0.name.lowercased()) }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        }
        return comps.string ?? canon
    }

    private func parseSelectionClipDraft(from dict: [String: Any]) -> SelectionClipDraft? {
        guard let rawSelected = (dict["selected_text"] as? String)?.webTrimmed, !rawSelected.isEmpty else { return nil }
        let rawContext = (dict["context_sentence"] as? String)?.webTrimmed ?? ""
        let contextSentence = rawContext.isEmpty ? rawSelected : rawContext
        let resolved = StudyClip.resolveDisplaySelection(
            selectedText: rawSelected, contextSentence: contextSentence,
            start: WebSharedJSON.intValue(dict["highlight_start"]) ?? 0,
            end: WebSharedJSON.intValue(dict["highlight_end"]) ?? 0
        )
        let r = dict["rect"] as? [String: Any] ?? [:]
        let zoom = Double(webView?.pageZoom ?? CGFloat(pageZoom))
        let sx = (WebSharedJSON.doubleValue(r["x"]) ?? 0) * zoom
        let sy = (WebSharedJSON.doubleValue(r["y"]) ?? 0) * zoom
        let sw = max(0, WebSharedJSON.doubleValue(r["width"]) ?? 0) * zoom
        let sh = max(0, WebSharedJSON.doubleValue(r["height"]) ?? 0) * zoom
        let b = webView?.bounds ?? .zero
        let hasBounds = b.width > 0 && b.height > 0
        let cx = hasBounds ? min(max(sx, 0), Double(b.width)) : max(0, sx)
        let cy = hasBounds ? min(max(sy, 0), Double(b.height)) : max(0, sy)
        let isFullyHighlighted = (dict["is_fully_highlighted"] as? Bool) ?? (dict["overlaps_highlight"] as? Bool) ?? false
        let hlCount = max(0, WebSharedJSON.intValue(dict["page_highlight_count"]) ?? selectionState.pageHighlightCount)
        selectionState.updatePageHighlightCount(hlCount)
        return SelectionClipDraft(
            selectedText: resolved.selectedText.isEmpty ? rawSelected : resolved.selectedText,
            contextSentence: contextSentence, highlightStart: resolved.highlightStart, highlightEnd: resolved.highlightEnd,
            note: "", skill: Skill(rawValue: (dict["skill"] as? String)?.webLowerTrimmed ?? "reading") ?? .reading,
            sourceTest: (dict["source_test"] as? String)?.webTrimmed ?? "",
            sourceURL: (dict["source_url"] as? String)?.webTrimmed ?? currentURL?.absoluteString ?? "",
            anchorX: cx, anchorY: cy, anchorWidth: hasBounds ? min(sw, max(0, Double(b.width) - cx)) : sw,
            anchorHeight: hasBounds ? min(sh, max(0, Double(b.height) - cy)) : sh,
            overlapsHighlight: isFullyHighlighted, pageHighlightCount: hlCount
        )
    }

    private func load(url: URL) {
        guard Self.isAllowedPracticeURL(url) else { return }
        didLastNavigationFail = false
        lastNavigationError = nil
        if webProcessTerminatedNeedsManualReload {
            webProcessTerminatedNeedsManualReload = false
            if let webView {
                prepareWebViewForRecovery(webView)
                attachPureModeRuleListIfNeeded(to: webView)
            }
        }
        activeSelectionClip = nil
        lastAutoCapturePayloadForFailure = nil
        cancelProactivePrefetchIfRouteChanged(to: url)
        explicitLoadGeneration &+= 1
        pendingURL = webView == nil ? url : nil
        webView?.load(URLRequest(url: url))
    }

    private func applyPureModeToWebView(_ enabled: Bool) {
        if !enabled { activeSelectionClip = nil }
        guard let webView else { return }
        applyPureModeToWebView(enabled, in: webView)
    }

    internal func applyPureModeToWebView(_ enabled: Bool, in webView: WKWebView) {
        hasToggledPureModeInSession = true
        let ucc = webView.configuration.userContentController
        installUserScripts(on: ucc, pureModeEnabled: enabled)
        let current = webView.url
        lastSyncedPureMode = (navigationGeneration, current, enabled)
        evalJS(KoolearnPurifier.togglePureModeJS(enabled: enabled), in: webView) { this, wv, _, error in
            if let error {
                this.handlePureModeScriptError(error, source: "applyPureMode", enabled: enabled, url: wv.url ?? current)
            }
        }
        if enabled {
            attachPureModeRuleListIfNeeded(to: webView)
            if let url = webView.url { _ = redirectMarketingEntryIfNeeded(url: url, in: webView, checkThrottle: false) }
        } else { ucc.removeAllContentRuleLists() }
    }

    public func applyPureModeForTesting(_ enabled: Bool, in webView: WKWebView) {
        applyPureModeToWebView(enabled, in: webView)
    }

    public func installUserScriptsForTesting(
        on ucc: WKUserContentController, pureModeEnabled: Bool, webView: WKWebView? = nil
    ) {
        installUserScripts(on: ucc, pureModeEnabled: pureModeEnabled, targetWebView: webView)
    }

    public func getOrCreateWebViewForTesting() -> WKWebView {
        getOrCreateWebView()
    }

    public static func resetCaptureBridgeCacheForTesting(loader: (@Sendable () -> String?)? = nil) {
        captureBridgeDiskLoaderOverrideForTesting.withLock { $0 = loader }
        captureBridgeLoadToken &+= 1
        captureBridgeDiskLoadTask?.cancel()
        captureBridgeDiskLoadTask = nil
        cachedCaptureBridgeSource = nil
        cachedLateCaptureBridgeScript = nil
        cachedCaptureBridgeUserScript = nil
        didAttemptDiskCaptureBridgeLoad = false
    }

    public func handleNavigationCommittedForTesting(in webView: WKWebView) {
        handleNavigationCommitted(in: webView)
    }

    public func handleNavigationFinishedForTesting(in webView: WKWebView) {
        handleNavigationFinished(in: webView)
    }

    public func handleObservedURLChangeForTesting(_ value: URL?, in webView: WKWebView?) {
        handleObservedURLChange(value, in: webView)
    }

    private static let allowedAuthReasonTokens: Set<String> = [
        "api_401", "api_7206", "api_logout", "api_not_login", "api_auth_info",
        "dom_logged_in", "dom_logged_out", "dom_api_conflict", "cookie_change",
        "poll_unresolved", "logout_url", "dom_loading", "dom_unknown", "non_koolearn",
    ]
    private static let notableAuthReasonTokens: Set<String> = ["api_401", "api_7206", "dom_api_conflict"]

    private static func sanitizedAuthReason(_ raw: String?) -> String {
        guard let token = raw?.webLowerTrimmed, !token.isEmpty else { return "" }
        if allowedAuthReasonTokens.contains(token) { return token }
        let cleaned = token.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return String(cleaned.prefix(32))
    }

    private static func sanitizedAuthSource(_ raw: String?) -> String {
        guard let token = raw?.webLowerTrimmed, !token.isEmpty else { return "" }
        let cleaned = token.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ":" || $0 == "-") }
        return String(cleaned.prefix(48))
    }

    private func recordAuthStateEvent(
        entityId: String, loggedIn: Bool?, prevLoggedIn: Bool, prevResolved: Bool,
        confidence: KoolearnLoginSignalConfidence, reason: String, source: String,
        awaitingLogin: Bool, extra: [String: String] = [:]
    ) {
        let hp = Self.hostPath(for: webView?.url ?? currentURL)
        if Self.notableAuthReasonTokens.contains(reason) || entityId == "poll_unresolved" {
            Self.logger.warning("Auth state signal (event=\(entityId, privacy: .public), reason=\(reason, privacy: .public), confidence=\(confidence.rawValue, privacy: .public), host_path=\(hp.combined, privacy: .public))")
        } else {
            Self.logger.info("Auth state transition (event=\(entityId, privacy: .public), reason=\(reason, privacy: .public), confidence=\(confidence.rawValue, privacy: .public))")
        }
        guard let recorder = observabilityRecorder else { return }
        var meta = extra
        meta["logged_in"] = loggedIn.map { $0 ? "true" : "false" } ?? "unknown"
        meta["prev_logged_in"] = prevResolved ? (prevLoggedIn ? "true" : "false") : "unresolved"
        meta["resolved"] = hasResolvedLoginState ? "true" : "false"
        meta["confidence"] = confidence.rawValue
        for (k, v) in [("reason", reason), ("source", source), ("host", hp.host), ("path", hp.path), ("host_path", hp.combined)] where !v.isEmpty { meta[k] = v }
        if awaitingLogin { meta["awaiting_login"] = "true" }
        recorder.recordUIEvent(type: .authState, entityType: "auth", entityId: entityId, meta: meta)
        let authCode = reason.isEmpty ? entityId : reason
        if loggedIn == true && (awaitingLogin || (prevResolved && !prevLoggedIn)) {
            recorder.recordErrorAndRecovery(
                category: .auth, source: "KoolearnWebController", code: authCode,
                message: "Auth session restored (\(entityId))", recovery: .reauth, extra: meta
            )
        } else if Self.notableAuthReasonTokens.contains(reason) || entityId == "poll_unresolved"
            || (prevResolved && prevLoggedIn && loggedIn == false)
        {
            recorder.recordErrorAndRecovery(
                category: .auth, source: "KoolearnWebController", code: authCode,
                message: "Auth state failure or session loss (\(entityId), reason=\(authCode))", recovery: nil, extra: meta
            )
        }
    }

    private func handleLoginStateMessage(_ body: Any) {
        guard let dict = WebSharedJSON.decodeDict(from: body) else { return }
        let confidence = KoolearnLoginSignalConfidence(rawValue: (dict["confidence"] as? String) ?? "") ?? .none
        let source = dict["source"] as? String
        let reason = dict["reason"] as? String
        let settled = applyLoginStateSignal(
            loggedIn: dict["logged_in"] as? Bool, confidence: confidence,
            isFinalCheck: false, awaitingLogin: isAwaitingLoginCompletion,
            source: source, reason: reason
        )
        if settled { lastBridgeLoginMessageGeneration = navigationGeneration }
        if !settled, confidence == .domSidebarLogout, managedTasks[.loginState] == nil,
           isEffectiveWebViewVisible, let wv = webView {
            scheduleLoginStateChecks(in: wv)
        }
    }

    internal func handleCookiesDidChange() {
        guard isAwaitingLoginCompletion, isEffectiveWebViewVisible, let wv = webView,
              let url = wv.url, Self.isAllowedPracticeURL(url) else { return }
        scheduleManagedTask(.cookieRecheck) { [weak self, weak wv] in
            try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
            guard !Task.isCancelled, let self, let wv,
                  self.isAwaitingLoginCompletion, self.isEffectiveWebViewVisible else { return }
            self.scheduleLoginStateChecks(in: wv, awaitingLogin: true)
        }
    }

    @discardableResult
    public func applyLoginStateSignal(
        loggedIn: Bool?, confidence: KoolearnLoginSignalConfidence,
        isFinalCheck: Bool = false, awaitingLogin: Bool = false,
        source: String? = nil, reason: String? = nil
    ) -> Bool {
        let currentGen = navigationGeneration
        let prevLoggedIn = isLoggedIn
        let prevResolved = hasResolvedLoginState
        let cleanReason = Self.sanitizedAuthReason(reason)
        let cleanSource = Self.sanitizedAuthSource(source)

        func emitIfRelevant(
            effectiveReason: String? = nil, conflictSuppressed: Bool = false, allowUnresolvedTransition: Bool = false
        ) {
            let resolvedReason = effectiveReason ?? cleanReason
            let stateChanged = (prevLoggedIn != isLoggedIn)
                || (!prevResolved && hasResolvedLoginState && (allowUnresolvedTransition || confidence != .none))
            let isNotable = Self.notableAuthReasonTokens.contains(resolvedReason) || conflictSuppressed
            guard stateChanged || isNotable else { return }
            let entityId: String = conflictSuppressed ? "dom_api_conflict"
                : (hasResolvedLoginState ? (isLoggedIn ? "logged_in" : "logged_out") : "unresolved")
            var extra: [String: String] = [:]
            if conflictSuppressed { extra["conflict_suppressed"] = "true" }
            if stateChanged { extra["state_changed"] = "true" }
            recordAuthStateEvent(
                entityId: entityId, loggedIn: hasResolvedLoginState ? isLoggedIn : loggedIn,
                prevLoggedIn: prevLoggedIn, prevResolved: prevResolved, confidence: confidence,
                reason: resolvedReason, source: cleanSource, awaitingLogin: awaitingLogin, extra: extra
            )
        }

        func commit(_ value: Bool) {
            if isLoggedIn != value { isLoggedIn = value }
            if !hasResolvedLoginState { hasResolvedLoginState = true }
        }
        func confirmLoggedIn() -> Bool {
            loginAuthConfirmedGeneration = currentGen
            loginAuthConfirmedValue = true
            clearAwaitingLoginCompletion()
            commit(true)
            cancelManagedTask(.loginState)
            emitIfRelevant(effectiveReason: cleanReason.isEmpty ? "dom_logged_in" : cleanReason)
            return true
        }
        func confirmLoggedOut() -> Bool {
            commit(false)
            emitIfRelevant(effectiveReason: cleanReason.isEmpty ? "dom_logged_out" : cleanReason)
            if awaitingLogin && !isFinalCheck {
                return false
            }
            loginAuthConfirmedGeneration = currentGen
            loginAuthConfirmedValue = false
            cancelManagedTask(.loginState)
            return true
        }
        switch confidence {
        case .authoritative:
            guard let loggedIn else { return false }
            return loggedIn ? confirmLoggedIn() : confirmLoggedOut()
        case .domPositive:
            return loggedIn == true ? confirmLoggedIn() : false
        case .domHeaderLogout, .domLogoutTransition:
            guard loggedIn == false else { return false }
            if confidence == .domHeaderLogout, loginAuthConfirmedGeneration == currentGen,
               loginAuthConfirmedValue == true {
                emitIfRelevant(effectiveReason: "dom_api_conflict", conflictSuppressed: true)
                return true
            }
            return confirmLoggedOut()
        case .domSidebarLogout:
            guard loggedIn == false else { return false }
            if loginAuthConfirmedGeneration == currentGen, loginAuthConfirmedValue == true {
                emitIfRelevant(effectiveReason: "dom_api_conflict", conflictSuppressed: true)
                return true
            }
            if isFinalCheck {
                commit(false)
                emitIfRelevant(effectiveReason: cleanReason.isEmpty ? "dom_logged_out" : cleanReason)
                return true
            }
            return false
        case .none:
            if isFinalCheck && !hasResolvedLoginState { hasResolvedLoginState = true }
            if Self.notableAuthReasonTokens.contains(cleanReason) {
                emitIfRelevant()
            }
            return false
        }
    }

    public static func loginStateCheckDelays(awaitingLogin: Bool, afterPiggyback: Bool = false) -> [Duration] {
        if awaitingLogin {
            return afterPiggyback
                ? [.milliseconds(600), .milliseconds(1200), .milliseconds(1700)]
                : [.zero, .milliseconds(600), .milliseconds(1200), .milliseconds(1700)]
        }
        return afterPiggyback
            ? [.milliseconds(1200), .milliseconds(2500)]
            : [.milliseconds(250), .milliseconds(1250), .milliseconds(2500)]
    }

    private func scheduleLoginStateChecks(
        in webView: WKWebView,
        awaitingLogin: Bool = false,
        afterPiggyback: Bool = false
    ) {
        cancelManagedTask(.loginState)
        guard let url = webView.url, Self.isAllowedPracticeURL(url) else { return }
        let expectedGen = navigationGeneration
        let delays = Self.loginStateCheckDelays(awaitingLogin: awaitingLogin, afterPiggyback: afterPiggyback)
        scheduleManagedTask(.loginState) { [weak self, weak webView] in
            var lastReason = ""
            for (index, delay) in delays.enumerated() {
                if delay > .zero { try? await Task.sleep(for: delay, clock: .suspending) }
                guard !Task.isCancelled, let self, self.isEffectiveWebViewVisible,
                      let activeWV = self.webView ?? webView else { return }
                if !awaitingLogin && self.navigationGeneration != expectedGen { return }
                let alreadySettled: Bool
                if awaitingLogin {
                    alreadySettled = self.loginAuthConfirmedGeneration == expectedGen
                        && self.loginAuthConfirmedValue == true
                } else {
                    alreadySettled = self.loginAuthConfirmedGeneration == expectedGen
                        && self.loginAuthConfirmedValue != nil
                }
                if alreadySettled { return }
                let check = await self.refreshLoginStateWithReason(
                    in: activeWV, isFinalCheck: index == delays.count - 1, awaitingLogin: awaitingLogin
                )
                if !check.reason.isEmpty { lastReason = check.reason }
                if check.settled {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            var extra: [String: String] = ["polls": "\(delays.count)"]
            if !lastReason.isEmpty { extra["last_reason"] = lastReason }
            self.recordAuthStateEvent(
                entityId: "poll_unresolved", loggedIn: self.hasResolvedLoginState ? self.isLoggedIn : nil,
                prevLoggedIn: self.isLoggedIn, prevResolved: self.hasResolvedLoginState,
                confidence: .none, reason: "poll_unresolved", source: "login_poll",
                awaitingLogin: awaitingLogin, extra: extra
            )
        }
    }

    private func refreshLoginStateWithReason(
        in webView: WKWebView, isFinalCheck: Bool = false, awaitingLogin: Bool = false
    ) async -> (settled: Bool, reason: String) {
        let script = """
        (() => {
          const host = String((window.location && window.location.hostname) || "").toLowerCase();
          if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return JSON.stringify({ logged_in: null, confidence: "none", reason: "non_koolearn" });
          if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.detectLoginState === "function") return JSON.stringify(window.__ieltsWorkbenchBridge.detectLoginState());
          \(Self.isSiteHiddenJSSnippet)
          const hasVisible = (sel) => Array.from(document.querySelectorAll(sel)).some((el) => !isSiteHidden(el));
          if (hasVisible('[class*="personal-center__"], [class*="personal-info__"], [class*="user-panel-login__"], [class*="practice-list-login__"], [class*="user-header-name__"], [class*="UserInfo_isLogin__"], [class*="UserInfo_user-name__"]')) return JSON.stringify({ logged_in: true, confidence: "dom_positive", reason: "dom_logged_in" });
          if (hasVisible('[class*="login-box__"] [class*="placeholder__"], [class*="style_header-wrap__"] [class*="style_placeholder__"]')) return JSON.stringify({ logged_in: null, confidence: "none", reason: "dom_loading" });
          if (hasVisible('[class*="button-ieltsLogin__"], [class*="button-Login__"]')) return JSON.stringify({ logged_in: false, confidence: "dom_header_logout", reason: "dom_logged_out" });
          if (hasVisible('.user-login-btn, [class*="UserInfo_login__"], [class*="style_no-login-warp__"]')) return JSON.stringify({ logged_in: false, confidence: "dom_sidebar_logout", reason: "dom_logged_out" });
          return JSON.stringify({ logged_in: null, confidence: "none", reason: "dom_unknown" });
        })();
        """
        let rawJSON: String?
        if let testEval = jsEvaluatorForTesting {
            let outcome = testEval(script, webView)
            rawJSON = outcome.error == nil ? (outcome.result as? String) : nil
        } else {
            rawJSON = (try? await webView.evaluateJavaScript(script)) as? String
        }
        let dict = rawJSON.flatMap(WebSharedJSON.decodeDict(from:))
        let confidence = dict.flatMap { KoolearnLoginSignalConfidence(rawValue: ($0["confidence"] as? String) ?? "") } ?? .none
        let rawReason = dict?["reason"] as? String
        let rawSource = dict?["source"] as? String
        let settled = applyLoginStateSignal(
            loggedIn: dict?["logged_in"] as? Bool, confidence: confidence,
            isFinalCheck: isFinalCheck, awaitingLogin: awaitingLogin,
            source: rawSource ?? "login_poll", reason: rawReason
        )
        return (settled, Self.sanitizedAuthReason(rawReason))
    }

    @discardableResult
    private static func startCaptureBridgeDiskLoadTaskIfNeeded() -> Task<String?, Never>? {
        guard !didAttemptDiskCaptureBridgeLoad else { return nil }
        if let existing = captureBridgeDiskLoadTask { return existing }
        let task = Task.detached(priority: .utility) {
            if let override = Self.captureBridgeDiskLoaderOverrideForTesting.withLock({ $0 }) {
                return override()
            }
            return Self.loadCaptureBridgeSourceFromDisk()
        }
        captureBridgeDiskLoadTask = task
        return task
    }

    private static func loadCaptureBridgeSourceIfNeeded() async -> String? {
        if didAttemptDiskCaptureBridgeLoad { return cachedCaptureBridgeSource }
        let token = captureBridgeLoadToken
        guard let loadTask = startCaptureBridgeDiskLoadTaskIfNeeded() else {
            return cachedCaptureBridgeSource
        }
        let loaded = await loadTask.value
        if captureBridgeLoadToken == token {
            captureBridgeDiskLoadTask = nil
            if !didAttemptDiskCaptureBridgeLoad {
                didAttemptDiskCaptureBridgeLoad = true
                cachedCaptureBridgeSource = loaded
                cachedLateCaptureBridgeScript = loaded.map { $0 + "\n;\"ok\";" }
                cachedCaptureBridgeUserScript = loaded.map {
                    WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: true)
                }
            }
        }
        return cachedCaptureBridgeSource
    }

    private func recordCaptureBridgeMissingOnDiskOnce() {
        guard !didRecordCaptureBridgeMissingOnDisk else { return }
        didRecordCaptureBridgeMissingOnDisk = true
        Self.logger.warning("Capture bridge user script unavailable on disk during installUserScripts")
        recordWebHealthEvent(
            entityType: "script", entityId: "capture_bridge_missing_on_disk",
            meta: ["event": "capture_bridge_load_failed"]
        )
    }

    private func scheduleCaptureBridgeAttachmentAfterDiskLoad(
        for ucc: WKUserContentController, targetWebView: WKWebView?
    ) {
        scheduleManagedTask(.captureBridgeLoad) { [weak self, weak ucc, weak targetWebView] in
            _ = await Self.loadCaptureBridgeSourceIfNeeded()
            guard !Task.isCancelled, let self else { return }
            guard let bridgeScript = Self.cachedCaptureBridgeUserScript else {
                self.recordCaptureBridgeMissingOnDiskOnce()
                return
            }
            guard let ucc else { return }
            let existingScripts = ucc.userScripts
            if !existingScripts.contains(where: { $0 === bridgeScript }) {
                ucc.removeAllUserScripts()
                ucc.addUserScript(bridgeScript)
                for script in existingScripts {
                    ucc.addUserScript(script)
                }
            }
            let activeWebView = targetWebView ?? self.webView
            guard let wv = activeWebView,
                  wv.configuration.userContentController === ucc,
                  let activeURL = wv.url,
                  Self.isAllowedPracticeURL(activeURL),
                  !wv.isLoading || self.didCommitCurrentNavigation else { return }
            _ = await self.injectLateCaptureBridge(
                in: wv, caller: "async_bridge_load", prefix: "", url: activeURL, withTimeout: false
            )
        }
    }

    private func installUserScripts(
        on ucc: WKUserContentController, pureModeEnabled: Bool, targetWebView: WKWebView? = nil
    ) {
        if lastInstalledPureMode == pureModeEnabled && !ucc.userScripts.isEmpty { return }
        lastInstalledPureMode = pureModeEnabled
        ucc.removeAllUserScripts()
        if let bridgeScript = Self.cachedCaptureBridgeUserScript {
            ucc.addUserScript(bridgeScript)
        } else if Self.didAttemptDiskCaptureBridgeLoad {
            recordCaptureBridgeMissingOnDiskOnce()
        } else {
            scheduleCaptureBridgeAttachmentAfterDiskLoad(for: ucc, targetWebView: targetWebView)
        }
        ucc.addUserScript(KoolearnPurifier.makeStyleUserScript(initiallyEnabled: pureModeEnabled))
        ucc.addUserScript(KoolearnPurifier.makeObserverUserScript(initiallyEnabled: pureModeEnabled))
    }

    private func ensureCompiledRuleList() async -> WKContentRuleList? {
        if let compiledRuleList { return compiledRuleList }
        if let existingTask = ruleListLoadTask { return await existingTask.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            guard let list = await AdBlockRules.loadOrCompileRuleList(observabilityRecorder: self?.observabilityRecorder) else {
                return nil
            }
            self?.compiledRuleList = list
            return list
        }
        ruleListLoadTask = task
        let result = await task.value
        ruleListLoadTask = nil
        return result
    }

    private nonisolated static func performOnMain(_ block: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(block) } else { Task { @MainActor in block() } }
    }

    internal func handleObservedURLChange(_ value: URL?, in wv: WKWebView?) {
        let previousURL = currentURL
        if previousURL != value {
            if activeSelectionClip != nil { activeSelectionClip = nil }
            cancelProactivePrefetchIfRouteChanged(to: value)
            currentURL = value
            let isLogout = Self.isKoolearnLogoutURL(value)
            if isLogout {
                applyLoginStateSignal(loggedIn: false, confidence: .authoritative, source: "url_change", reason: "logout_url")
            } else if !(wv?.isLoading ?? false) {
                let sameOrigin = value.map {
                    Self.isAllowedPracticeURL($0) && previousURL?.host?.lowercased() == $0.host?.lowercased()
                } ?? false
                if !(sameOrigin && loginAuthConfirmedValue == true) { clearLoginAuthConfirmation() }
            }
            if let wv, !wv.isLoading {
                let shouldSyncHighlights = !isLogout && Self.shouldSyncPageHighlights(for: value)
                if !shouldSyncHighlights && !isLogout && selectionState.pageHighlightCount != 0 {
                    selectionState.updatePageHighlightCount(0)
                }
                let shouldSyncRoute = value.map {
                    Self.isAutoCaptureResultURL($0) || Self.isAutoCaptureResultURL(previousURL)
                } ?? false
                if let value, Self.isAllowedPracticeURL(value), shouldSyncHighlights || shouldSyncRoute {
                    coalesceNavigationSync(
                        in: wv,
                        url: value,
                        syncRoute: shouldSyncRoute,
                        syncHighlights: shouldSyncHighlights,
                        detectLogin: false,
                        allowLateBridgeInstall: Self.isAutoCaptureResultURL(value)
                    )
                }
            }
        }
        guard let value else { return }
        lastLoadedURL = value
        if !redirectMarketingEntryIfNeeded(url: value, in: wv) { syncActiveTab(for: value) }
        let hostPath = Self.hostPath(for: value).combined
        if !hostPath.isEmpty && hostPath != lastRecordedNavHostPath {
            lastRecordedNavHostPath = hostPath
            recordPracticeNavEvent(action: "url_change", url: value, tab: activeTab)
        }
    }

    private func attachKVO(to webView: WKWebView) {
        observations.forEach { $0.invalidate() }
        func bind<V: Sendable>(
            _ kp: KeyPath<WKWebView, V> & Sendable, _ apply: @escaping @MainActor (KoolearnWebController, WKWebView, V) -> Void
        ) -> NSKeyValueObservation {
            webView.observe(kp, options: [.initial, .new]) { [weak self] wv, _ in
                let value = wv[keyPath: kp]
                Self.performOnMain { [weak self, weak wv] in if let self, let wv { apply(self, wv, value) } }
            }
        }
        observations = [
            bind(\.canGoBack) { c, _, v in if c.canGoBack != v { c.canGoBack = v } },
            bind(\.canGoForward) { c, _, v in if c.canGoForward != v { c.canGoForward = v } },
            bind(\.isLoading) { c, _, v in c.loadProgress.updateLoading(v) },
            bind(\.estimatedProgress) { c, _, v in c.loadProgress.updateEstimatedProgress(v) },
            bind(\.url) { c, wv, v in c.handleObservedURLChange(v, in: wv) },
        ]
        teardownBox.setObservations(observations)
    }

    private func evaluateStringResultWithTimeout(webView: WKWebView, script: String) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                do { return try await webView.evaluateJavaScript(script) as? String }
                catch { throw KoolearnWebError.captureEvaluationFailed(error.localizedDescription) }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10), clock: .suspending)
                throw KoolearnWebError.captureEvaluationFailed("页面抓取超时（10 秒），请刷新页面后重试。")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private static func clampZoom(_ z: Double) -> Double { z.isFinite ? ((min(max(z, minZoom), maxZoom) * 10.0).rounded() / 10.0) : 1.0 }

    nonisolated private static func normalizedLowerPath(of url: URL) -> String {
        url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    nonisolated private static func sameNormalizedPath(_ lhs: URL, _ rhs: URL) -> Bool {
        isAllowedPracticeURL(lhs) && isAllowedPracticeURL(rhs)
            && normalizedLowerPath(of: lhs) == normalizedLowerPath(of: rhs)
    }

    nonisolated private static let allowedAuthSignalHosts: Set<String> = [
        "ielts.koolearn.com", "liuxue.koolearn.com", "i.koolearn.com", "login.koolearn.com",
    ]
    nonisolated private static let allowedNavigationHostSuffixes: [String] = [
        "koolearn.com", "koocdn.com", "xdf.cn", "weixin.qq.com", "wx.qq.com", "geetest.com",
    ]

    nonisolated internal static func isAllowedPracticeHost(_ host: String) -> Bool {
        var h = host.webLowerTrimmed
        while h.hasSuffix(".") { h.removeLast() }
        return ["ielts.koolearn.com", "liuxue.koolearn.com"].contains(h)
    }

    nonisolated public static func isAllowedAuthSignalHost(_ host: String) -> Bool {
        var h = host.webLowerTrimmed
        while h.hasSuffix(".") { h.removeLast() }
        return allowedAuthSignalHosts.contains(h)
    }

    nonisolated public static func isAllowedNavigationHost(_ rawHost: String?) -> Bool {
        guard var host = rawHost?.webLowerTrimmed, !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        return allowedNavigationHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    nonisolated public static func navigationDecision(
        for url: URL?, isMainFrame: Bool, isUserInitiatedLink: Bool
    ) -> WebNavigationDecision {
        guard let url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" {
            let lowerAbs = url.absoluteString.lowercased()
            return (lowerAbs == "about:blank" || lowerAbs == "about:srcdoc") ? .allow : .cancel
        }
        if scheme == "data" || scheme == "blob" {
            return !isMainFrame ? .allow : .cancel
        }
        guard scheme == "https" || scheme == "http" else { return .cancel }
        if isAllowedNavigationHost(url.host) { return .allow }
        if isUserInitiatedLink && scheme == "https" { return .openExternally }
        return .cancel
    }

    internal func recordNavigationPolicyEvent(entityId: String, url: URL?, isMainFrame: Bool, isPopup: Bool = false) {
        let safeScheme = ObsSanitizer.sanitizeText(url?.scheme?.lowercased() ?? "", maxLength: 32)
        recordWebHealthEvent(
            entityType: "navigation_policy", entityId: entityId, url: url,
            meta: [
                "event": entityId, "scheme": safeScheme,
                "is_main_frame": isMainFrame ? "true" : "false",
                "is_popup": isPopup ? "true" : "false",
            ]
        )
    }

    public func evaluateMarketingRedirectPolicy(
        url: URL?, isMainFrame: Bool, isPopup: Bool = false
    ) -> Bool {
        guard isPureModeEnabled, isMainFrame, Self.shouldRedirectMarketingEntry(url: url) else { return false }
        if allowMarketingRedirect() {
            recordNavigationPolicyEvent(
                entityId: isPopup ? "marketing_popup_redirected" : "marketing_entry_redirected",
                url: url, isMainFrame: isMainFrame, isPopup: isPopup
            )
            return true
        }
        recordNavigationPolicyEvent(
            entityId: isPopup ? "marketing_popup_redirect_throttled" : "marketing_entry_redirect_throttled",
            url: url, isMainFrame: isMainFrame, isPopup: isPopup
        )
        return false
    }

    public func recordMediaCaptureDeniedEvent(
        protocol scheme: String, host: String, type: WKMediaCaptureType, reason: String, url: URL? = nil
    ) {
        let safeScheme = ObsSanitizer.sanitizeText(scheme.lowercased(), maxLength: 32)
        let safeHost = ObsSanitizer.sanitizeText(host.lowercased(), maxLength: 180)
        let safeReason = ObsSanitizer.sanitizeText(reason, maxLength: 64)
        let captureType = Self.mediaCaptureTypeName(type)
        ObsLog.web.warning(
            "WebView media capture denied (reason=\(safeReason, privacy: .public), type=\(captureType, privacy: .public), scheme=\(safeScheme, privacy: .public), host=\(safeHost, privacy: .public))"
        )
        let recentMessage = "WebView media capture denied (\(safeReason), type=\(captureType), origin=\(safeScheme)://\(safeHost))"
        recordWebHealthEvent(
            entityType: "media_capture",
            entityId: "media_capture_denied",
            url: url,
            meta: [
                "event": "media_capture_denied",
                "reason": safeReason,
                "capture_type": captureType,
                "origin_scheme": safeScheme,
                "origin_host": safeHost,
            ],
            recentErrorCode: "media_capture_\(safeReason)",
            recentErrorMessage: recentMessage
        )
    }

    nonisolated internal static func isAllowedPracticeURL(_ url: URL) -> Bool {
        WebSharedJSON.isHTTPURL(url) && url.host.map(isAllowedPracticeHost) == true
    }

    nonisolated public static func isKoolearnLogoutURL(_ url: URL?) -> Bool {
        guard let url, WebSharedJSON.isHTTPURL(url), WebSharedJSON.isKoolearnHost(url.host) else { return false }
        return url.path.lowercased().contains("/logout")
    }

    nonisolated private static func inferredTab(for url: URL?) -> KoolearnPracticeTab {
        guard let path = url?.path.lowercased() else { return .cambridge }
        if path.contains("/ielts/practice/practical") { return .zhenjing }
        return (path.contains("/mock") || path.contains("/newmock") || path.contains("/paper")) ? .mock : .cambridge
    }

    nonisolated public static func shouldGrantMediaCapture(protocol scheme: String, host: String, type: WKMediaCaptureType) -> Bool {
        type == .microphone && scheme.lowercased() == "https" && isAllowedPracticeHost(host)
    }

    nonisolated public static func mediaCaptureTypeName(_ type: WKMediaCaptureType) -> String {
        switch type {
        case .camera: return "camera"
        case .microphone: return "microphone"
        case .cameraAndMicrophone: return "camera_and_microphone"
        @unknown default: return "unknown_\(type.rawValue)"
        }
    }

    nonisolated public static func mediaCaptureDenialReason(
        protocol scheme: String, host: String, type: WKMediaCaptureType,
        authorizationStatus: AVAuthorizationStatus, requestAccessGranted: Bool? = nil
    ) -> String? {
        guard shouldGrantMediaCapture(protocol: scheme, host: host, type: type) else {
            return "origin_or_type_denied"
        }
        switch authorizationStatus {
        case .authorized:
            return nil
        case .notDetermined:
            return requestAccessGranted == true ? nil : "av_access_denied"
        case .denied:
            return "av_status_denied"
        case .restricted:
            return "av_status_restricted"
        @unknown default:
            return "av_status_unknown"
        }
    }

    internal static func shouldRedirectMarketingEntry(url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased() else { return false }
        let path = normalizedLowerPath(of: url)
        if host == "ielts.koolearn.com" { return path.isEmpty || path == "index" || path == "index.html" }
        return host == "liuxue.koolearn.com" && (path == "ielts" || path == "ielts/practice")
    }

    nonisolated public static func isBlockedAICorrectionURL(_ url: URL?) -> Bool {
        guard let url, WebSharedJSON.isHTTPURL(url), let host = url.host, isAllowedPracticeHost(host) else { return false }
        let path = normalizedLowerPath(of: url)
        return path == "ielts/write/score"
            || path.hasPrefix("ielts/write/score/")
            || path == "ielts/mock/success/writepay"
    }

    private static var resolvedGeistBase64WithoutDiskLoad: String? {
        if let reg = registeredGeistWebFontBase64, !reg.isEmpty { return reg }
        return didAttemptDiskGeistFontLoad ? cachedDiskGeistWebFontBase64 : nil
    }

    private static func geistWebFontInjectionSourceIfReady() -> String? {
        if let cached = cachedGeistWebFontScriptSource { return cached }
        guard let base64 = resolvedGeistBase64WithoutDiskLoad, !base64.isEmpty else { return nil }
        let source = """
        (() => { "use strict";
          const h = String((window.location && window.location.hostname) || "").toLowerCase();
          if ((h !== "ielts.koolearn.com" && h !== "liuxue.koolearn.com") || window.__ieltsWbGeistFontInstalled) return;
          window.__ieltsWbGeistFontInstalled = true;
          let b64 = \(WebSharedJSON.jsStringLiteral(base64)), started = false;
          const release = () => { b64 = null; document.removeEventListener("securitypolicyviolation", onCSP); };
          const fallback = () => {
            if (started || !b64) return;
            if (typeof FontFace !== "function" || !document.fonts || typeof document.fonts.add !== "function") { release(); return; }
            started = true;
            try {
              const bin = atob(b64); release();
              const bytes = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i += 1) bytes[i] = bin.charCodeAt(i);
              new FontFace("Geist", bytes.buffer, { weight: "400 700", style: "normal", display: "swap" }).load().then((f) => document.fonts.add(f)).catch(() => {});
            } catch (_) { release(); }
          };
          function onCSP(ev) { if (String((ev && (ev.effectiveDirective || ev.violatedDirective)) || "").toLowerCase().indexOf("font-src") !== -1) fallback(); }
          document.addEventListener("securitypolicyviolation", onCSP);
          const inject = () => {
            const root = document.documentElement; if (!root) return false;
            if (!document.getElementById("ielts-wb-geist-font") && b64) {
              const s = document.createElement("style"); s.id = "ielts-wb-geist-font"; s.type = "text/css";
              s.textContent = '@font-face { font-family: "Geist"; src: url("data:font/ttf;base64,' + b64 + '") format("truetype"); font-weight: 400 700; font-style: normal; font-display: swap; }';
              (document.head || root).appendChild(s);
            }
            if (!document.fonts || typeof document.fonts.load !== "function") release();
            else document.fonts.load('400 14px "Geist"').then((fs) => (!Array.isArray(fs) || !fs.length) ? fallback() : release()).catch(fallback);
            return true;
          };
          if (!inject()) document.addEventListener("DOMContentLoaded", inject, { once: true });
        })();
        """
        cachedGeistWebFontScriptSource = source
        return source
    }

    private nonisolated static func loadResourceData(bundles: [Bundle], name: String, ext: String, subdirs: [String?] = [nil]) -> Data? {
        for bundle in bundles {
            for subdir in subdirs {
                if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: subdir),
                   let data = try? Data(contentsOf: url), !data.isEmpty { return data }
            }
        }
        return nil
    }

    private nonisolated static func loadGeistVariableFontBase64FromDisk() -> String? {
        let vb = "IELTSWorkbench_IELTSViews.bundle"
        let bundles = [
            Bundle.main.resourceURL.flatMap { Bundle(url: $0.appending(component: vb, directoryHint: .isDirectory)) },
            Bundle(url: Bundle.module.bundleURL.deletingLastPathComponent().appending(component: vb, directoryHint: .isDirectory)), Bundle.main,
        ].compactMap { $0 } + Bundle.allBundles
        return loadResourceData(bundles: bundles, name: "Geist[wght]", ext: "ttf", subdirs: ["Fonts", "Resources/Fonts", nil])?
            .base64EncodedString()
    }

    private nonisolated static func loadCaptureBridgeSourceFromDisk() -> String? {
        let bundles = [
            Bundle.module, Bundle.main,
            Bundle.main.resourceURL.flatMap { Bundle(url: $0.appending(component: "IELTSWorkbench_IELTSWeb.bundle", directoryHint: .isDirectory)) },
        ].compactMap { $0 }
        let loaded = loadResourceData(bundles: bundles, name: "KoolearnCaptureBridge", ext: "js")
            .flatMap { String(data: $0, encoding: .utf8) }
        if loaded == nil {
            logger.error("Failed to load KoolearnCaptureBridge.js from resource bundles")
        }
        return loaded
    }
}

private final class WebViewTeardownBox: Sendable {
    private struct State {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var observations: [NSKeyValueObservation] = []
        var messageNames: [String] = []
        weak var webView: WKWebView?
        var cookieObserver: WeakCookieStoreObserver?
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    func insertTask(_ task: Task<Void, Never>, id: UUID) { state.withLockUnchecked { $0.tasks[id] = task } }
    func removeTask(id: UUID) { state.withLockUnchecked { _ = $0.tasks.removeValue(forKey: id) } }
    func setObservations(_ next: [NSKeyValueObservation]) {
        let previous = state.withLockUnchecked { state -> [NSKeyValueObservation] in
            let old = state.observations
            state.observations = next
            return old
        }
        previous.forEach { $0.invalidate() }
    }
    func register(webView: WKWebView, messageNames: [String], cookieObserver: WeakCookieStoreObserver? = nil) {
        state.withLockUnchecked {
            $0.webView = webView; $0.messageNames = messageNames; $0.cookieObserver = cookieObserver
        }
    }
    private func drainState() -> ([Task<Void, Never>], [NSKeyValueObservation], WKWebView?, [String], WeakCookieStoreObserver?) {
        state.withLockUnchecked {
            let snap = (Array($0.tasks.values), $0.observations, $0.webView, $0.messageNames, $0.cookieObserver)
            $0.tasks.removeAll(); $0.observations.removeAll(); $0.webView = nil; $0.messageNames.removeAll(); $0.cookieObserver = nil
            return snap
        }
    }
    func clearAndCancelTasks() { drainState().0.forEach { $0.cancel() } }
    @MainActor
    static func detachHandlers(from wv: WKWebView, messageNames: [String], cookieObserver: WeakCookieStoreObserver?) {
        let ucc = wv.configuration.userContentController
        messageNames.forEach { ucc.removeScriptMessageHandler(forName: $0) }
        if let cookieObserver { wv.configuration.websiteDataStore.httpCookieStore.remove(cookieObserver) }
        wv.navigationDelegate = nil; wv.uiDelegate = nil
    }
    func cleanUpOnDealloc() {
        let (pendingTasks, obs, wv, names, cookieObs) = drainState()
        pendingTasks.forEach { $0.cancel() }; obs.forEach { $0.invalidate() }
        if let wv { Task { @MainActor in Self.detachHandlers(from: wv, messageNames: names, cookieObserver: cookieObs) } }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var controller: KoolearnWebController?
    init(controller: KoolearnWebController) { self.controller = controller }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let frameInfo = message.frameInfo
        let origin = WebScriptMessageOrigin(
            isMainFrame: frameInfo.isMainFrame,
            scheme: frameInfo.securityOrigin.protocol,
            host: frameInfo.securityOrigin.host,
            url: frameInfo.request.url
        )
        controller?.handleScriptMessage(name: message.name, body: message.body, origin: origin)
    }
}

private final class WeakCookieStoreObserver: NSObject, WKHTTPCookieStoreObserver {
    private weak var controller: KoolearnWebController?
    init(controller: KoolearnWebController) { self.controller = controller }
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { controller?.handleCookiesDidChange() }
}

private final class WebContextMenuCopyProxy: NSObject, NSMenuItemValidation {
    weak var controller: KoolearnWebController?
    private weak var originalTarget: AnyObject?
    private var originalAction: Selector?

    func wrap(_ item: NSMenuItem, controller: KoolearnWebController) {
        self.controller = controller
        self.originalTarget = item.target
        self.originalAction = item.action
        item.target = self
        item.action = #selector(handleCopyMenuItem(_:))
    }

    func reset() {
        originalTarget = nil
        originalAction = nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        true
    }

    @objc private func handleCopyMenuItem(_ sender: NSMenuItem) {
        MainActor.assumeIsolated {
            let target = originalTarget
            let action = originalAction
            sender.target = target
            sender.action = action
            controller?.recordWebContextMenuEvent(action: "select", itemId: "copy", itemTitle: sender.title)
            if let action {
                NSApp.sendAction(action, to: target, from: sender)
            } else {
                NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
            }
        }
    }
}

private final class KoolearnFocusWebView: WKWebView {
    private typealias LookupMenuPayload = (clickPoint: NSPoint, fallbackTerm: String?)
    weak var controller: KoolearnWebController?
    private let copyProxy = WebContextMenuCopyProxy()
    private static let geistMenuFont: NSFont? = NSFont(name: "Geist-Regular", size: 14)

    override func hitTest(_ point: NSPoint) -> NSView? {
        (controller?.isPracticeSurfaceVisible ?? true) ? super.hitTest(point) : nil
    }

    private func makeMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let font = Self.geistMenuFont, !title.isEmpty {
            item.attributedTitle = NSAttributedString(string: title, attributes: [.font: font])
        }
        return item
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let controller else { return }
        copyProxy.reset()
        let clickPoint = convert(event.locationInWindow, from: nil)
        let selectionIds: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierSearchWeb"]
        let hasWebKitSelectionItem = menu.items.contains { selectionIds.contains($0.identifier?.rawValue ?? "") }

        for item in menu.items where item.identifier?.rawValue == "WKMenuItemIdentifierCopy" {
            copyProxy.wrap(item, controller: controller)
        }

        for idx in menu.items.indices.reversed() where menu.items[idx].identifier?.rawValue == "WKMenuItemIdentifierLookUp" {
            let item = menu.items[idx]
            let replacement = makeMenuItem(title: item.title, action: #selector(handleLocalDictionaryLookUpMenuItem(_:)))
            replacement.identifier = NSUserInterfaceItemIdentifier("IELTSLocalDictionaryLookUp")
            let fallbackTerm = LocalDictionaryFormatter.extractTermFromLookupMenuTitle(item.title)
            replacement.representedObject = (clickPoint, fallbackTerm) as LookupMenuPayload
            menu.removeItem(at: idx)
            menu.insertItem(replacement, at: idx)
        }

        let hasSelection = controller.activeSelectionClip != nil || hasWebKitSelectionItem
        let hasHighlights = controller.selectionState.pageHighlightCount > 0
        defer {
            controller.recordWebContextMenuEvent(
                action: "open",
                itemId: "webview_context_menu",
                meta: [
                    "pure_mode": controller.isPureModeEnabled ? "true" : "false",
                    "has_selection": hasSelection ? "true" : "false",
                    "has_highlights": hasHighlights ? "true" : "false",
                    "item_count": "\(menu.items.count)",
                ]
            )
        }

        guard controller.isPureModeEnabled else { return }

        guard hasSelection || hasHighlights else { return }
        var insertedIndex = 0
        func insert(_ title: String, _ action: Selector) {
            menu.insertItem(makeMenuItem(title: title, action: action), at: insertedIndex)
            insertedIndex += 1
        }
        if hasSelection && !menu.items.contains(where: { $0.title == "收入词句" }) {
            insert("收入词句", #selector(handleQuickSaveSelectionMenuItem(_:)))
        }
        if hasSelection {
            let full = controller.activeSelectionClip?.overlapsHighlight ?? false
            insert(full ? "取消高亮" : "高亮",
                   full ? #selector(handleRemoveHighlightMenuItem(_:)) : #selector(handleHighlightSelectionMenuItem(_:)))
        } else if hasHighlights {
            insert("取消此处高亮", #selector(handleRemoveHighlightMenuItem(_:)))
        }
        if hasHighlights { insert("清除本页高亮", #selector(handleClearPageHighlightsMenuItem(_:))) }
        if insertedIndex > 0 { menu.insertItem(.separator(), at: insertedIndex) }
    }

    @objc private func handleLocalDictionaryLookUpMenuItem(_ sender: NSMenuItem) {
        let payload = sender.representedObject as? LookupMenuPayload
        var extra: [String: String] = [:]
        if let term = payload?.fallbackTerm?.webTrimmed, !term.isEmpty {
            extra["term"] = ObsSanitizer.capLearningContent(term, maxLength: 120)
        }
        controller?.recordWebContextMenuEvent(action: "select", itemId: "lookup", itemTitle: sender.title, meta: extra)
        controller?.triggerLocalDictionaryLookupFromContextMenu(
            clickPoint: payload?.clickPoint ?? NSPoint(x: bounds.midX, y: bounds.midY), fallbackTerm: payload?.fallbackTerm
        )
    }
    @objc private func handleQuickSaveSelectionMenuItem(_ sender: Any?) {
        let title = (sender as? NSMenuItem)?.title ?? "收入词句"
        controller?.recordWebContextMenuEvent(action: "select", itemId: "quick_save_clip", itemTitle: title)
        controller?.triggerQuickSaveSelectionFromContextMenu()
    }
    @objc private func handleHighlightSelectionMenuItem(_ sender: Any?) {
        let title = (sender as? NSMenuItem)?.title ?? "高亮"
        controller?.recordWebContextMenuEvent(action: "select", itemId: "highlight_add", itemTitle: title)
        controller?.highlightCurrentSelectionFromContextMenu()
    }
    @objc private func handleRemoveHighlightMenuItem(_ sender: Any?) {
        let title = (sender as? NSMenuItem)?.title ?? "取消高亮"
        controller?.recordWebContextMenuEvent(action: "select", itemId: "highlight_remove", itemTitle: title)
        controller?.removeHighlightsFromContextMenu()
    }
    @objc private func handleClearPageHighlightsMenuItem(_ sender: Any?) {
        let title = (sender as? NSMenuItem)?.title ?? "清除本页高亮"
        controller?.recordWebContextMenuEvent(action: "select", itemId: "highlight_clear_page", itemTitle: title)
        controller?.clearPageHighlights()
    }
}

@MainActor
private final class WebViewNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var controller: KoolearnWebController?
    init(controller: KoolearnWebController) { self.controller = controller }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let isMain = navigationAction.targetFrame?.isMainFrame ?? false
        let decisionIsMain = navigationAction.targetFrame?.isMainFrame ?? true
        let isUserLink = navigationAction.navigationType == .linkActivated
        let targetURL = navigationAction.request.url
        let decision = KoolearnWebController.navigationDecision(
            for: targetURL, isMainFrame: decisionIsMain, isUserInitiatedLink: isUserLink
        )
        switch decision {
        case .cancel:
            controller?.recordNavigationPolicyEvent(entityId: "navigation_policy_blocked", url: targetURL, isMainFrame: decisionIsMain)
            return decisionHandler(.cancel)
        case .openExternally:
            controller?.recordNavigationPolicyEvent(entityId: "navigation_opened_externally", url: targetURL, isMainFrame: decisionIsMain)
            decisionHandler(.cancel)
            if let targetURL { NSWorkspace.shared.open(targetURL) }
            return
        case .allow:
            break
        }
        if let controller, isMain, KoolearnWebController.isKoolearnLogoutURL(targetURL) {
            controller.applyLoginStateSignal(
                loggedIn: false, confidence: .authoritative, source: "navigation_policy", reason: "logout_url"
            )
        }
        if let controller, controller.isPureModeEnabled, isMain,
           KoolearnWebController.isBlockedAICorrectionURL(targetURL) {
            controller.recordNavigationPolicyEvent(entityId: "ai_correct_policy_blocked", url: targetURL, isMainFrame: decisionIsMain)
            return decisionHandler(.cancel)
        }
        if let controller,
           controller.evaluateMarketingRedirectPolicy(url: targetURL, isMainFrame: isMain, isPopup: false) {
            decisionHandler(.cancel)
            return controller.selectTab(.cambridge)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { controller?.handleNavigationCommitted(in: webView) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { controller?.handleNavigationFinished(in: webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFail(error, provisional: false, in: webView)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFail(error, provisional: true, in: webView)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { controller?.handleWebContentProcessTerminated(in: webView) }

    private func handleFail(_ error: Error, provisional: Bool, in webView: WKWebView) {
        controller?.handleNavigationFailed(
            cancelled: WebSharedJSON.isURLCancelledError(error), error: error, provisional: provisional, url: webView.url
        )
    }

    private static func logOrRecordMediaCaptureDenied(
        controller: KoolearnWebController?, protocol scheme: String, host: String,
        type: WKMediaCaptureType, reason: String, url: URL?
    ) {
        if let controller {
            controller.recordMediaCaptureDeniedEvent(
                protocol: scheme, host: host, type: type, reason: reason, url: url
            )
        } else {
            let safeScheme = ObsSanitizer.sanitizeText(scheme.lowercased(), maxLength: 32)
            let safeHost = ObsSanitizer.sanitizeText(host.lowercased(), maxLength: 180)
            let safeReason = ObsSanitizer.sanitizeText(reason, maxLength: 64)
            let captureType = KoolearnWebController.mediaCaptureTypeName(type)
            ObsLog.web.warning(
                "WebView media capture denied (reason=\(safeReason, privacy: .public), type=\(captureType, privacy: .public), scheme=\(safeScheme, privacy: .public), host=\(safeHost, privacy: .public), controller=deallocated)"
            )
        }
    }

    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        let originScheme = origin.protocol
        let originHost = origin.host
        let pageURL = webView.url ?? frame.request.url
        guard KoolearnWebController.shouldGrantMediaCapture(protocol: originScheme, host: originHost, type: type) else {
            Self.logOrRecordMediaCaptureDenied(
                controller: controller, protocol: originScheme, host: originHost,
                type: type, reason: "origin_or_type_denied", url: pageURL
            )
            return decisionHandler(.deny)
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            decisionHandler(.grant)
        case .notDetermined:
            Task { @MainActor [weak self, weak webView] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    Self.logOrRecordMediaCaptureDenied(
                        controller: self?.controller, protocol: originScheme, host: originHost,
                        type: type, reason: "av_access_denied", url: webView?.url ?? pageURL
                    )
                }
                decisionHandler(granted ? .grant : .deny)
            }
        case .denied, .restricted:
            let reason = KoolearnWebController.mediaCaptureDenialReason(
                protocol: originScheme, host: originHost, type: type, authorizationStatus: status
            ) ?? "av_status_unknown"
            Self.logOrRecordMediaCaptureDenied(
                controller: controller, protocol: originScheme, host: originHost,
                type: type, reason: reason, url: pageURL
            )
            decisionHandler(.deny)
        @unknown default:
            Self.logOrRecordMediaCaptureDenied(
                controller: controller, protocol: originScheme, host: originHost,
                type: type, reason: "av_status_unknown", url: pageURL
            )
            decisionHandler(.deny)
        }
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let targetURL = navigationAction.request.url
        let isUserLink = navigationAction.navigationType == .linkActivated
        let decision = KoolearnWebController.navigationDecision(
            for: targetURL, isMainFrame: true, isUserInitiatedLink: isUserLink
        )
        switch decision {
        case .cancel:
            controller?.recordNavigationPolicyEvent(entityId: "popup_policy_blocked", url: targetURL, isMainFrame: true, isPopup: true)
        case .openExternally:
            controller?.recordNavigationPolicyEvent(entityId: "popup_opened_externally", url: targetURL, isMainFrame: true, isPopup: true)
            if let targetURL { NSWorkspace.shared.open(targetURL) }
        case .allow:
            if let controller, controller.isPureModeEnabled,
               KoolearnWebController.isBlockedAICorrectionURL(targetURL) {
                controller.recordNavigationPolicyEvent(entityId: "ai_correct_popup_blocked", url: targetURL, isMainFrame: true, isPopup: true)
            } else if let controller,
               controller.evaluateMarketingRedirectPolicy(url: targetURL, isMainFrame: true, isPopup: true) {
                controller.selectTab(.cambridge)
            } else if navigationAction.targetFrame == nil || !(navigationAction.targetFrame?.isMainFrame ?? true) {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }

    private func presentSheetAlert(
        in webView: WKWebView, message: String, includeCancel: Bool,
        accessory: NSView? = nil, completion: @escaping (Bool) -> Void
    ) {
        guard let window = webView.window, controller?.isPracticeSurfaceVisible ?? true else { return completion(false) }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        if includeCancel { alert.addButton(withTitle: "取消") }
        alert.accessoryView = accessory
        alert.beginSheetModal(for: window) { completion($0 == .alertFirstButtonReturn) }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void
    ) { presentSheetAlert(in: webView, message: message, includeCancel: false) { _ in completionHandler() } }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void
    ) { presentSheetAlert(in: webView, message: message, includeCancel: true, completion: completionHandler) }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void
    ) {
        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        inputField.stringValue = defaultText ?? ""
        presentSheetAlert(in: webView, message: prompt, includeCancel: true, accessory: inputField) {
            completionHandler($0 ? inputField.stringValue : nil)
        }
    }
}

public struct KoolearnWebView: NSViewRepresentable {
    private let controller: KoolearnWebController
    public init(controller: KoolearnWebController) { self.controller = controller }
    public func makeNSView(context: Context) -> WKWebView { controller.getOrCreateWebView() }
    public func updateNSView(_ nsView: WKWebView, context: Context) { controller.applyDesiredZoom(to: nsView) }
}
