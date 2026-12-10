import AppKit
import AVFoundation
import Combine
import Foundation
import IELTSData
import OSLog
import SwiftUI
import WebKit

private extension String {
    var webTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var webLowerTrimmed: String { webTrimmed.lowercased() }
}

public enum KoolearnPracticeTab: String, CaseIterable, Identifiable, Sendable {
    case cambridge, mock, zhenjing
    public var id: String { rawValue }
    public var title: String { self == .cambridge ? "雅思真题" : (self == .mock ? "雅思模考" : "雅思真经") }
    public var url: URL {
        let path = self == .cambridge ? "/ielts/practice/listen/"
            : (self == .mock ? "/ielts/newmock/" : "/ielts/practice/practical/write/")
        return URL(string: "https://liuxue.koolearn.com\(path)")!
    }
}

public enum KoolearnLoginSignalConfidence: String, Sendable {
    case authoritative, none
    case domPositive = "dom_positive"
    case domHeaderLogout = "dom_header_logout"
    case domLogoutTransition = "dom_logout_transition"
    case domSidebarLogout = "dom_sidebar_logout"
}

public struct AutoCaptureFailureEvent: Equatable, Sendable {
    public let reason: String
    public let url: String
    public let pageKind: String
    public let fingerprint: String
    public let retries: Int
    public var triggerSource: String = ""
    public var bridgeDiagnostics: [String: Int] = [:]
    public var detail: String = ""
}

public struct CaptureRunContext: Sendable {
    public let runId: String
    public let sourceUrl: String
    public let pageKind: String
    public let captureFingerprint: String
    public let triggerSource: String
    public let jsRetries: Int
    public let completenessTier: Int
    public let payloadBytes: Int
    public let parseMs: Double
    public let parseErrorCode: String?
    public let parseErrorDetail: String?
    public let parseDiagnostics: [CaptureParseDiagnostic]
    public let bridgeDiagnostics: [String: Int]
    public let rawPayloadData: Data?

    public init(
        runId: String = UUID().uuidString.lowercased(), sourceUrl: String, pageKind: String,
        captureFingerprint: String = "", triggerSource: String = "unknown", jsRetries: Int = 0,
        completenessTier: Int = 0, parseMs: Double = 0, payloadBytes: Int = 0,
        parseErrorCode: String? = nil, parseErrorDetail: String? = nil,
        parseDiagnostics: [CaptureParseDiagnostic] = [], bridgeDiagnostics: [String: Int] = [:],
        rawPayloadData: Data? = nil
    ) {
        self.runId = runId.isEmpty ? UUID().uuidString.lowercased() : runId
        self.sourceUrl = sourceUrl
        self.pageKind = pageKind
        self.captureFingerprint = captureFingerprint
        self.triggerSource = triggerSource.isEmpty ? "unknown" : triggerSource
        self.jsRetries = max(0, jsRetries)
        self.completenessTier = max(0, completenessTier)
        self.parseMs = max(0, parseMs.isFinite ? parseMs : 0)
        self.payloadBytes = max(0, payloadBytes)
        self.parseErrorCode = parseErrorCode
        self.parseErrorDetail = parseErrorDetail
        self.parseDiagnostics = parseDiagnostics
        self.bridgeDiagnostics = bridgeDiagnostics
        self.rawPayloadData = rawPayloadData
    }

    fileprivate init(
        runId: String, sourceUrl: String, fingerprint: String, triggerSource: String, payloadData: Data, parseResult: CaptureParseResult
    ) {
        let t = parseResult.bridgeTelemetry
        self.init(
            runId: runId, sourceUrl: sourceUrl, pageKind: parseResult.pageKind, captureFingerprint: fingerprint,
            triggerSource: triggerSource, jsRetries: t?.jsRetries ?? 0, completenessTier: t?.completenessTier ?? 0,
            parseMs: parseResult.parseMs, payloadBytes: payloadData.count, parseErrorCode: parseResult.errorCode,
            parseErrorDetail: parseResult.errorDetail, parseDiagnostics: parseResult.diagnostics,
            bridgeDiagnostics: t?.diagnosticsMap ?? [:], rawPayloadData: payloadData
        )
    }

    public func makeMetaJSON(extra: [String: String] = [:]) -> String? {
        var meta = extra
        if !triggerSource.isEmpty && triggerSource != "unknown" { meta["trigger_source"] = triggerSource }
        if completenessTier > 0 { meta["completeness_tier"] = "\(completenessTier)" }
        for (k, v) in bridgeDiagnostics where v > 0 { meta["bridge_\(k)"] = "\(v)" }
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
        static let allNames = [
            autoCapture, selection, quickSaveSelection, quickHighlight, mediaDiscovered, loginState,
        ]
    }

    private enum ManagedTaskSlot: Hashable {
        case surfaceLeaveTrim, loginState, awaitingLoginReset, cookieRecheck
        case visibilityHide, processRecovery, catalogFocus
    }

    nonisolated internal static let desktopSafariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.6 Safari/605.1.15"
    private static let logger = Logger(subsystem: "com.ielts.workbench", category: "KoolearnWebController")
    private static let processCrashBackoffNanoseconds: [UInt64] = [250_000_000, 1_000_000_000, 2_500_000_000]
    private static let explicitFingerprintRegex =
        try? NSRegularExpression(pattern: #""source_fingerprint"\s*:\s*("(?:[^"\\]|\\.)*")"#)
    private static let cachedCaptureBridgeSource: String? = loadCaptureBridgeSourceFromDisk()
    private static let cachedCaptureBridgeUserScript: WKUserScript? = cachedCaptureBridgeSource.map {
        WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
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

    public var shouldShowLoginButton: Bool { hasResolvedLoginState && !isLoggedIn }
    public var activeSelectionClip: SelectionClipDraft? {
        get { selectionState.activeSelectionClip }
        set { selectionState.updateActiveSelectionClip(newValue) }
    }

    public var isPracticeSurfaceVisible: Bool = true {
        didSet { if oldValue != isPracticeSurfaceVisible { updateEffectiveWebViewVisibility() } }
    }
    public var observabilityRecorder: ObservabilityRecorder?
    public var onAutoCaptureDetected: ((CaptureDraft, String) -> Void)?
    public var onAutoCaptureDetectedWithContext: ((CaptureDraft, String, CaptureRunContext) -> Void)?
    public var onAutoCaptureFailed: ((AutoCaptureFailureEvent) -> Void)?
    public var onExplicitReload: (() -> Void)?
    public var onQuickSaveSelection: ((SelectionClipDraft) -> Void)?
    public var onHighlightStatusChanged: ((String) -> Void)?
    public var onHighlightActionFailed: ((String) -> Void)?
    public var onPresentLocalDictionaryLookup: ((_ term: String, _ anchorRect: NSRect, _ positioningView: NSView) -> Void)?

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
            selectionState.updatePureMode(isPureModeEnabled)
            userDefaults.set(isPureModeEnabled, forKey: DefaultsKey.isPureModeEnabled)
            applyPureModeToWebView(isPureModeEnabled)
        }
    }

    private typealias PendingCatalogFocus = (targetPathPrefix: String, book: Int?, test: Int?, task: Int?, nonce: UInt64)
    private typealias ActiveAutoCaptureRunMeta = (
        generation: UInt64, runId: String, sourceUrl: String, fingerprint: String, payloadBytes: Int, triggerSource: String
    )

    private let userDefaults: UserDefaults
    private var attachmentStore: AttachmentStore?
    private var databaseManager: DatabaseManager?
    private var webView: KoolearnFocusWebView?
    private var navigationBridge: WebViewNavigationDelegate?
    private var observations: [NSKeyValueObservation] = []
    private var compiledRuleList: WKContentRuleList?
    private var ruleListLoadTask: Task<WKContentRuleList?, Never>?
    private var managedTasks: [ManagedTaskSlot: (id: UUID, task: Task<Void, Never>)] = [:]
    private var loginAuthConfirmedValue: Bool?
    private var loginAuthConfirmedGeneration: UInt64 = 0
    private var navigationGeneration: UInt64 = 0
    private var injectedGeistFontGeneration: UInt64 = 0
    private var lastBridgeLoginMessageGeneration: UInt64 = 0
    private var explicitLoadGeneration: UInt64 = 0
    private var catalogFocusNonce: UInt64 = 0
    private var autoCaptureParseGeneration: UInt64 = 0
    private var isAwaitingLoginCompletion = false
    private var isWindowVisible = true
    private var didCommitCurrentNavigation = false
    private var needsLoginStateCheckWhenVisible = false
    private var cookieObserver: WeakCookieStoreObserver?
    private var lastSurfaceLeaveMemoryTrimUptime: TimeInterval = -1000
    private var lastSyncedPureMode: (gen: UInt64, url: URL?, enabled: Bool?) = (0, nil, nil)
    private var pendingURL: URL?
    private var lastLoadedURL: URL?
    private var pendingCatalogFocus: PendingCatalogFocus?
    private var marketingRedirectTimestamps: [Date] = []
    private var contentProcessCrashTimestamps: [Date] = []
    private var activeAutoCaptureParseTasks: [String: Task<Void, Never>] = [:]
    private var activeAutoCaptureParseMeta: [String: ActiveAutoCaptureRunMeta] = [:]
    private var lastAutoCapturePayloadForFailure: (routeKey: String, fingerprint: String, payloadData: Data)?
    private var persistedFailureRawKeys: Set<String> = []
    private var lastRecordedNavHostPath = ""
    private var lastPrefetchRouteKey = ""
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
    }

    deinit { teardownBox.cleanUpOnDealloc() }

    // MARK: - Managed Task Slots & Shared Navigation Helpers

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

    private func resetNavigationState(reason: String, resetLoginAuth: Bool = false, clearFailureState: Bool = true) {
        activeSelectionClip = nil
        didCommitCurrentNavigation = false
        navigationGeneration &+= 1
        injectedGeistFontGeneration = 0
        lastBridgeLoginMessageGeneration = 0
        if resetLoginAuth {
            loginAuthConfirmedGeneration = 0
            loginAuthConfirmedValue = nil
        }
        if clearFailureState {
            lastAutoCapturePayloadForFailure = nil
            persistedFailureRawKeys.removeAll()
        }
        cancelAllAutoCaptureParseTasks(notifyIncomplete: false, reason: reason)
    }

    private func attachPureModeRuleListIfNeeded(to webView: WKWebView) {
        guard isPureModeEnabled else { return }
        if let ruleList = compiledRuleList { return webView.configuration.userContentController.add(ruleList) }
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, let ruleList = await self.ensureCompiledRuleList(),
                  self.isPureModeEnabled else { return }
            webView.configuration.userContentController.add(ruleList)
        }
    }

    private var isBridgeLoginSettledForCurrentNav: Bool {
        (loginAuthConfirmedGeneration == navigationGeneration && loginAuthConfirmedValue != nil)
            || (lastBridgeLoginMessageGeneration == navigationGeneration && hasResolvedLoginState)
    }

    // MARK: - Public Navigation & Studio Controls

    public func selectTab(_ tab: KoolearnPracticeTab) {
        cancelCatalogFocus()
        if activeTab != tab { activeTab = tab }
        activeSelectionClip = nil
        recordPracticeNavEvent(action: "select_tab", url: tab.url, tab: tab)
        load(url: tab.url)
    }

    private func navigateHistory(action: String, forward: Bool) {
        cancelCatalogFocus()
        activeSelectionClip = nil
        recordPracticeNavEvent(action: action, url: currentURL, tab: activeTab)
        if forward { webView?.goForward() } else { webView?.goBack() }
    }

    public func goBack() { navigateHistory(action: "go_back", forward: false) }
    public func goForward() { navigateHistory(action: "go_forward", forward: true) }

    public func reload() {
        webProcessTerminatedNeedsManualReload = false
        resetNavigationState(reason: "reload")
        recordPracticeNavEvent(action: "reload", url: webView?.url ?? currentURL, tab: activeTab)
        onExplicitReload?()
        if let webView, webView.url != nil { webView.reload() } else {
            cancelCatalogFocus()
            load(url: activeTab.url)
        }
    }

    private func prepareWebViewForRecovery(_ webView: WKWebView) {
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        webView.pageZoom = CGFloat(pageZoom)
        installUserScripts(on: webView.configuration.userContentController, pureModeEnabled: isPureModeEnabled)
    }

    public func recoverFromWebProcessTermination() {
        cancelManagedTask(.processRecovery)
        contentProcessCrashTimestamps.removeAll()
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        resetNavigationState(reason: "web_process_manual_recovery", resetLoginAuth: true)
        guard let webView else { return load(url: lastLoadedURL ?? currentURL ?? activeTab.url) }
        prepareWebViewForRecovery(webView)
        attachPureModeRuleListIfNeeded(to: webView)
        webView.load(URLRequest(url: webView.url ?? lastLoadedURL ?? currentURL ?? activeTab.url))
    }

    private func setZoom(_ target: Double) {
        let next = Self.clampZoom(target)
        if abs(next - pageZoom) > 1e-6 { pageZoom = next }
    }
    public func zoomIn() { setZoom(pageZoom + 0.1) }
    public func zoomOut() { setZoom(pageZoom - 0.1) }
    public func resetZoom() { setZoom(1.0) }

    public func setPureMode(_ enabled: Bool) {
        if isPureModeEnabled != enabled { isPureModeEnabled = enabled } else {
            selectionState.updatePureMode(enabled)
            userDefaults.set(enabled, forKey: DefaultsKey.isPureModeEnabled)
            applyPureModeToWebView(enabled)
        }
    }

    public func loadPracticeTarget(_ target: PlanTaskPracticeTarget) {
        cancelCatalogFocus()
        let targetURL = Self.resolveTargetURL(for: Self.resolvedPracticePath(for: target))
        syncActiveTab(for: targetURL)
        activeSelectionClip = nil
        recordPracticeNavEvent(action: "load_practice_target", url: targetURL, tab: activeTab)
        if (target.book != nil || target.test != nil || target.task != nil),
           let prefix = Self.normalizedCatalogFocusPath(for: targetURL) {
            catalogFocusNonce &+= 1
            pendingCatalogFocus = (prefix, target.book, target.test, target.task, catalogFocusNonce)
        }
        if let webView, let current = webView.url, Self.sameNormalizedURL(current, targetURL), !webView.isLoading {
            return scheduleCatalogFocusIfNeeded(in: webView)
        }
        load(url: targetURL)
    }

    public func setWindowVisibility(isVisible: Bool) {
        guard isWindowVisible != isVisible else { return }
        isWindowVisible = isVisible
        updateEffectiveWebViewVisibility()
    }

    private static let pruneTransientJSCachesScript = """
    (() => {
      if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.pruneMemoryCaches === "function") window.__ieltsWorkbenchBridge.pruneMemoryCaches();
      if (typeof window.__ieltsWorkbenchPrunePurifierCaches === "function") window.__ieltsWorkbenchPrunePurifierCaches();
    })();
    """

    public func handleMemoryPressure() {
        cancelSurfaceLeaveMemoryTrim()
        lastAutoCapturePayloadForFailure = nil
        Self.cachedGeistWebFontScriptSource = nil
        KoolearnMediaDownloader.clearResolvedURLCache()
        webView?.evaluateJavaScript(Self.pruneTransientJSCachesScript, completionHandler: nil)
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
    }

    public func trimTransientMemoryOnLeave() {
        cancelSurfaceLeaveMemoryTrim()
        guard !isPracticeSurfaceVisible, webView != nil else { return }
        scheduleManagedTask(.surfaceLeaveTrim) { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, !self.isPracticeSurfaceVisible,
                  let webView = self.webView, !webView.isLoading else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastSurfaceLeaveMemoryTrimUptime) >= 15.0 else { return }
            self.lastSurfaceLeaveMemoryTrimUptime = now
            KoolearnMediaDownloader.clearResolvedURLCache()
            _ = try? await webView.evaluateJavaScript(Self.pruneTransientJSCachesScript)
            guard !Task.isCancelled, !self.isPracticeSurfaceVisible else { return }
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
            loginAuthConfirmedGeneration = 0
            loginAuthConfirmedValue = nil
        }
        scheduleManagedTask(.awaitingLoginReset) { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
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
        cancelCatalogFocus()
        guard let wv = webView, !wv.isHidden else { return }
        if !isWindowVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return wv.isHidden = true }
        scheduleManagedTask(.visibilityHide) { [weak self, weak wv] in
            try? await Task.sleep(nanoseconds: 160_000_000)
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
    public func configureDatabaseManager(_ databaseManager: DatabaseManager) { self.databaseManager = databaseManager }

    private func resolvedAttachmentStore() -> AttachmentStore {
        if let attachmentStore { return attachmentStore }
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
        if normStatus.lowercased() == "accepted", let cached = lastAutoCapturePayloadForFailure {
            let routeKey = Self.canonicalPrefetchRouteKey(for: currentURL)
            if cached.fingerprint == trimmedFp || cached.fingerprint.isEmpty
                || (!routeKey.isEmpty && cached.routeKey == routeKey) { lastAutoCapturePayloadForFailure = nil }
        }
        let script = Self.bridgeInvokeJS(
            "notifyAutoCaptureResult", args: [Self.jsStringLiteral(trimmedFp), Self.jsStringLiteral(normStatus)]
        )
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    public func retryAutoCapture() {
        guard let webView else { return }
        let script = """
        (() => {
          if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.retryAutoCapture === "function") {
            window.__ieltsWorkbenchBridge.retryAutoCapture(); return "retried";
          }
          return "unavailable";
        })();
        """
        evalJS(script, in: webView) { this, wv, result, error in
            guard !(error == nil && (result as? String) == "retried") else { return }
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
        pendingCatalogFocus = nil
        cancelAllAutoCaptureParseTasks(notifyIncomplete: false, reason: "teardown")
        cancelProactivePrefetchTasks()
        lastAutoCapturePayloadForFailure = nil
        persistedFailureRawKeys.removeAll()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        if let wv = webView {
            WebViewTeardownBox.detachHandlers(from: wv, messageNames: ScriptMessageName.allNames, cookieObserver: cookieObserver)
        }
        cookieObserver = nil
        onAutoCaptureDetected = nil
        onAutoCaptureDetectedWithContext = nil
        onAutoCaptureFailed = nil
        onExplicitReload = nil
        onPresentLocalDictionaryLookup = nil
        teardownBox.clear(cancellingTasks: true)
    }

    // MARK: - Local Dictionary Lookup, Highlights & Login Trigger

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

    public func highlightCurrentSelection(fallbackDraft: SelectionClipDraft? = nil) {
        invokeHighlight("highlightCurrentSelection", fallback: fallbackDraft ?? activeSelectionClip, action: "add")
    }
    public func removeHighlightsInCurrentSelection(fallbackDraft: SelectionClipDraft? = nil) {
        invokeHighlight("removeHighlightsInCurrentSelection", fallback: fallbackDraft ?? activeSelectionClip, action: "remove")
    }
    public func clearPageHighlights() {
        invokeHighlight("clearPageHighlights", fallback: nil, action: "clear", includeArg: false)
    }

    private func invokeHighlight(_ method: String, fallback: SelectionClipDraft?, action: String, includeArg: Bool = true) {
        guard let webView else { return }
        let args = includeArg ? [Self.highlightFallbackJSONLiteral(from: fallback)] : []
        let missing = #"JSON.stringify({ ok: false, action: "none", reason: "bridge_unavailable" })"#
        let script = Self.bridgeInvokeJS(method, args: args, returnExpr: "JSON.stringify(r)", missingReturn: missing)
        activeSelectionClip = nil
        evalJS(script, in: webView) { this, _, result, error in
            guard error == nil, let jsonStr = result as? String, let dict = WebSharedJSON.decodeDict(from: jsonStr) else {
                let reason = error != nil ? "eval_error" : "invalid_result"
                this.onHighlightActionFailed?(Self.highlightFailureMessage(reason: reason, action: action))
                return
            }
            this.applyHighlightActionResult(dict, requestedAction: action)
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

    private func applyHighlightActionResult(_ dict: [String: Any], requestedAction: String? = nil) {
        if let count = WebSharedJSON.intValue(dict["count"]) { selectionState.updatePageHighlightCount(count) }
        guard (dict["ok"] as? Bool) == true else {
            let reason = (dict["reason"] as? String) ?? ""
            onHighlightActionFailed?(Self.highlightFailureMessage(reason: reason, action: requestedAction))
            return
        }
        if let msg = ["added": "已高亮", "removed": "已取消高亮", "cleared": "已清除高亮"][(dict["action"] as? String) ?? ""] {
            onHighlightStatusChanged?(msg)
        }
    }

    private func syncPageHighlightState(in webView: WKWebView) {
        let js = """
        (() => { const b = window.__ieltsWorkbenchBridge; if (!b || typeof b.getPageHighlightState !== "function") return null;
          if (typeof b.renderHighlights === "function") b.renderHighlights(); return JSON.stringify(b.getPageHighlightState()); })();
        """
        evalJS(js, in: webView) { this, _, result, _ in
            if let dict = result.flatMap(WebSharedJSON.decodeDict(from:)), let count = WebSharedJSON.intValue(dict["count"]) {
                this.selectionState.updatePageHighlightCount(count)
            }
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
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - Manual Capture & Media Cache Entry Points

    public func captureCurrentPageWithContext() async throws -> (draft: CaptureDraft, context: CaptureRunContext) {
        let runId = UUID().uuidString.lowercased()
        let activeUrlString = webView?.url?.absoluteString ?? currentURL?.absoluteString ?? ""
        func failManual(_ outcome: ObsCaptureOutcome, code: String, detail: String? = nil, error: Error) throws -> Never {
            recordFailureRun(
                runId: runId, sourceUrl: activeUrlString, outcome: outcome, code: code, detail: detail ?? error.localizedDescription,
                metaJSON: ObsCompactJSON.encodeDictionary(["trigger_source": "manual_capture"])
            )
            throw error
        }
        guard let webView else { try failManual(.incomplete, code: "web_view_not_ready", error: KoolearnWebError.webViewNotReady) }
        let evalScript = Self.bridgeInvokeJS("capture", returnExpr: "JSON.stringify(r)")
        var jsonString: String?
        var lateErr: String?
        do {
            jsonString = try await evaluateStringResultWithTimeout(webView: webView, script: evalScript)
            if jsonString == nil, let bridgeSource = Self.cachedCaptureBridgeSource {
                do { _ = try await evaluateStringResultWithTimeout(webView: webView, script: bridgeSource + "\n;\"ok\";") }
                catch {
                    lateErr = error.localizedDescription
                    Self.logger.notice("Late capture bridge injection failed: \(error.localizedDescription, privacy: .public)")
                }
                jsonString = try await evaluateStringResultWithTimeout(webView: webView, script: evalScript)
            }
        } catch {
            let detail = lateErr.map { "\(error.localizedDescription) (bridge_inject: \($0))" }
            try failManual(.incomplete, code: "capture_evaluation_failed", detail: detail, error: error)
        }
        guard let payloadString = jsonString else {
            let detail = lateErr.map { "bridgeNotLoaded (bridge_inject: \($0))" }
            try failManual(.incomplete, code: "bridge_not_loaded", detail: detail, error: KoolearnWebError.bridgeNotLoaded)
        }
        guard let payloadData = payloadString.data(using: .utf8) else {
            try failManual(.parseError, code: "invalid_capture_payload_utf8", error: KoolearnWebError.invalidCapturePayload)
        }
        let parseResult = await Task.detached(priority: .userInitiated) {
            KoolearnCaptureParser.parseWithDiagnostics(payloadData: payloadData)
        }.value
        let resolvedSourceUrl = parseResult.sourceUrl.isEmpty ? activeUrlString : parseResult.sourceUrl
        let resolvedFp = Self.captureFingerprint(for: parseResult.draft, fallback: parseResult.outerFingerprint)
        let context = CaptureRunContext(
            runId: runId, sourceUrl: resolvedSourceUrl, fingerprint: resolvedFp,
            triggerSource: "manual_capture", payloadData: payloadData, parseResult: parseResult
        )
        if parseResult.errorCode == "invalid_json" || parseResult.errorCode == "invalid_json_root" {
            let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(audit: nil, parseDiagnostics: parseResult.diagnostics)
            recordContextFailure(
                context, outcome: .parseError, fp: resolvedFp, code: parseResult.errorCode,
                detail: parseResult.errorDetail, anomaliesJSON: anomalies, rawData: payloadData
            )
        }
        scheduleProactiveMediaClone(for: parseResult.draft, dwellNanoseconds: 0)
        return (parseResult.draft, context)
    }

    nonisolated public func cacheRemoteMediaWithDiagnostics(
        _ draft: CaptureDraft, attachmentStore: AttachmentStore
    ) async -> KoolearnMediaDownloader.MediaCacheOutcome {
        await KoolearnMediaDownloader.cacheMediaIfNeeded(for: draft, attachmentStore: attachmentStore)
    }

    // MARK: - WKWebView Lifecycle, Navigation & Crash Recovery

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
                if let ruleList = await self.ensureCompiledRuleList(), self.isPureModeEnabled {
                    wv.configuration.userContentController.add(ruleList)
                }
                if self.explicitLoadGeneration == initialLoadGen && wv.url == nil && !wv.isLoading {
                    let resolved = self.pendingURL ?? initialURL
                    self.pendingURL = nil
                    wv.load(URLRequest(url: resolved))
                }
            }
        }
        return wv
    }

    private func redirectMarketingEntryIfNeeded(url: URL, in webView: WKWebView?, checkThrottle: Bool = true) -> Bool {
        guard isPureModeEnabled && Self.shouldRedirectMarketingEntry(url: url) else { return false }
        if !checkThrottle || allowMarketingRedirect() {
            if activeTab != .cambridge { activeTab = .cambridge }
            webView?.load(URLRequest(url: KoolearnPracticeTab.cambridge.url))
        }
        return true
    }

    private func syncHighlightsIfNeeded(in webView: WKWebView, for url: URL?) {
        if Self.shouldSyncPageHighlights(for: url) { syncPageHighlightState(in: webView) }
        else if selectionState.pageHighlightCount != 0 { selectionState.updatePageHighlightCount(0) }
    }

    internal func handleNavigationCommitted(in webView: WKWebView) {
        didCommitCurrentNavigation = true
        navigationGeneration &+= 1
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        applyDesiredZoom(to: webView)
        activeSelectionClip = nil
        if let url = webView.url {
            if Self.isKoolearnLogoutURL(url) { applyLoginStateSignal(loggedIn: false, confidence: .authoritative) }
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
        applyDesiredZoom(to: webView)
        if let url = webView.url, isPureModeEnabled && Self.shouldRedirectMarketingEntry(url: url) {
            if !alreadyCommitted { _ = redirectMarketingEntryIfNeeded(url: url, in: webView) }
            return
        }
        if !alreadyCommitted {
            handleNavigationCommitted(in: webView)
            didCommitCurrentNavigation = false
        }
        if Self.isKoolearnLogoutURL(webView.url) { applyLoginStateSignal(loggedIn: false, confidence: .authoritative) }
        else if isEffectiveWebViewVisible {
            needsLoginStateCheckWhenVisible = false
            if !isBridgeLoginSettledForCurrentNav { scheduleLoginStateChecks(in: webView) }
        } else { needsLoginStateCheckWhenVisible = true }
        injectGeistWebFontIfNeeded(in: webView)
        syncHighlightsIfNeeded(in: webView, for: webView.url)
        ensureCaptureBridgeInstalledIfNeeded(in: webView)
        scheduleCatalogFocusIfNeeded(in: webView)
    }

    public static func isAutoCaptureResultURL(_ url: URL?) -> Bool {
        guard let url, isAllowedPracticeURL(url) else { return false }
        let segments = url.path.lowercased().split(separator: "/")
        guard !segments.isEmpty else { return false }
        if segments.count >= 2 && segments[0] == "ielts" && segments[1] == "practice" { return false }
        if segments.contains("end") { return false }
        if segments.count >= 3 && segments[0] == "ielts"
            && (segments[1] == "mock" || segments[1] == "newmock" || segments[1] == "paper")
            && segments[2] == "result" { return false }
        return segments.contains("result") || segments.contains("analysis") || segments.contains("report")
    }

    private func syncBridgeRouteFromHost(in webView: WKWebView, url: URL, allowDeferredInstall: Bool = true) {
        guard Self.isAllowedPracticeURL(url) else { return }
        let expectedGen = navigationGeneration
        let script = Self.bridgeInvokeJS(
            "syncRouteFromHost", args: [Self.jsStringLiteral(url.absoluteString)],
            returnExpr: #"r ? "synced" : "noop""#, missingReturn: #""bridge_missing""#
        )
        evalJS(script, in: webView) { this, webView, result, error in
            guard allowDeferredInstall, error == nil, (result as? String) == "bridge_missing",
                  this.navigationGeneration == expectedGen,
                  let activeURL = webView.url, Self.isAutoCaptureResultURL(activeURL) else { return }
            this.ensureCaptureBridgeInstalledIfNeeded(in: webView)
        }
    }

    private func ensureCaptureBridgeInstalledIfNeeded(in webView: WKWebView) {
        guard let url = webView.url, Self.isAllowedPracticeURL(url) else { return }
        let expectedGen = navigationGeneration
        let checkScript = "Boolean(window.__ieltsWorkbenchBridge && window.__ieltsWorkbenchBridge.__installed);"
        evalJS(checkScript, in: webView) { this, webView, result, error in
            guard error == nil, this.navigationGeneration == expectedGen,
                  let activeURL = webView.url, Self.isAllowedPracticeURL(activeURL) else { return }
            if (result as? Bool) ?? ((result as? NSNumber)?.boolValue ?? false) {
                if Self.isAutoCaptureResultURL(activeURL) {
                    this.syncBridgeRouteFromHost(in: webView, url: activeURL, allowDeferredInstall: false)
                }
                return
            }
            guard let bridgeSource = Self.cachedCaptureBridgeSource else { return }
            Task { @MainActor [weak this, weak webView] in
                guard let this, let webView else { return }
                do {
                    _ = try await webView.evaluateJavaScript(bridgeSource + "\n;\"ok\";")
                    if Self.isAutoCaptureResultURL(activeURL) {
                        this.syncBridgeRouteFromHost(in: webView, url: activeURL, allowDeferredInstall: false)
                    }
                } catch { Self.logger.notice("Deferred capture bridge install failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    internal func handleNavigationFailed(cancelled: Bool) {
        didCommitCurrentNavigation = false
        guard !cancelled else { return }
        loadProgress.updateLoading(false)
        if !hasResolvedLoginState { hasResolvedLoginState = true }
    }

    private func syncPureModeStateIfNeeded(in webView: WKWebView) {
        let current = webView.url
        if lastSyncedPureMode.gen == navigationGeneration && lastSyncedPureMode.url == current
            && lastSyncedPureMode.enabled == isPureModeEnabled { return }
        lastSyncedPureMode = (navigationGeneration, current, isPureModeEnabled)
        webView.evaluateJavaScript(KoolearnPurifier.togglePureModeJS(enabled: isPureModeEnabled), completionHandler: nil)
    }

    private static func shouldSyncPageHighlights(for url: URL?) -> Bool {
        guard let url, isAllowedPracticeURL(url) else { return false }
        let p = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return p != "ielts/practice" && !p.hasPrefix("ielts/practice/") && !p.hasSuffix("/end") && !p.contains("/end/")
    }

    internal func handleWebContentProcessTerminated(in webView: WKWebView) {
        resetNavigationState(reason: "web_process_terminated", resetLoginAuth: true, clearFailureState: false)
        loadProgress.updateLoading(false)
        loadProgress.updateEstimatedProgress(0)
        let now = Date()
        contentProcessCrashTimestamps.removeAll { now.timeIntervalSince($0) > 30.0 }
        let attemptIndex = contentProcessCrashTimestamps.count
        guard attemptIndex < Self.processCrashBackoffNanoseconds.count else {
            if !webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = true }
            return
        }
        contentProcessCrashTimestamps.append(now)
        let backoffNs = Self.processCrashBackoffNanoseconds[attemptIndex]
        let targetURL = webView.url ?? lastLoadedURL ?? currentURL ?? activeTab.url
        scheduleManagedTask(.processRecovery) { [weak self, weak webView] in
            if backoffNs > 0 { try? await Task.sleep(nanoseconds: backoffNs) }
            guard !Task.isCancelled, let self, let webView else { return }
            self.prepareWebViewForRecovery(webView)
            if self.isPureModeEnabled {
                let ruleList: WKContentRuleList?
                if let cached = self.compiledRuleList { ruleList = cached }
                else { ruleList = await self.ensureCompiledRuleList() }
                guard !Task.isCancelled else { return }
                if let ruleList, self.isPureModeEnabled { webView.configuration.userContentController.add(ruleList) }
            }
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

    internal func handleScriptMessage(name: String, body: Any) {
        switch name {
        case ScriptMessageName.autoCapture: handleAutoCaptureMessage(body)
        case ScriptMessageName.selection:
            activeSelectionClip = (isPureModeEnabled && !(body is NSNull))
                ? (body as? [String: Any]).flatMap(parseSelectionClipDraft(from:)) : nil
        case ScriptMessageName.quickSaveSelection:
            guard isPureModeEnabled, let dict = body as? [String: Any], let draft = parseSelectionClipDraft(from: dict) else { return }
            onQuickSaveSelection?(draft)
            activeSelectionClip = nil
        case ScriptMessageName.quickHighlight:
            guard isPureModeEnabled else { return }
            activeSelectionClip = nil
            if let dict = body as? [String: Any] { applyHighlightActionResult(dict, requestedAction: nil) }
        case ScriptMessageName.mediaDiscovered: handleMediaDiscoveredMessage(body)
        case ScriptMessageName.loginState: handleLoginStateMessage(body)
        default: break
        }
    }

    internal func triggerQuickSaveSelectionFromContextMenu() {
        guard isPureModeEnabled else { return }
        let fallbackDraft = activeSelectionClip
        func emit(_ draft: SelectionClipDraft?) {
            guard let draft else { return }
            onQuickSaveSelection?(draft)
            activeSelectionClip = nil
        }
        guard let webView else { return emit(fallbackDraft) }
        let script = Self.bridgeInvokeJS("extractSelectionFromDOM", returnExpr: "r ? JSON.stringify(r) : null")
        evalJS(script, in: webView) { this, _, result, _ in
            guard this.isPureModeEnabled else { return }
            let resolved = result.flatMap(WebSharedJSON.decodeDict(from:))
                .flatMap { this.parseSelectionClipDraft(from: $0) } ?? fallbackDraft
            if let resolved {
                this.onQuickSaveSelection?(resolved)
                this.activeSelectionClip = nil
            }
        }
    }

    // MARK: - Auto-Capture Pipeline, Telemetry & Proactive Media Discovery

    public func receiveAutoCaptureMessage(_ body: Any) { handleAutoCaptureMessage(body) }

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

    private func recordFailureRun(
        runId: String = UUID().uuidString.lowercased(), sourceUrl: String, pageKind: String = "unknown",
        fp: String? = nil, outcome: ObsCaptureOutcome, jsRetries: Int = 0, parseMs: Double = 0,
        payloadBytes: Int = 0, code: String? = nil, detail: String? = nil, qualityJSON: String? = nil,
        anomaliesJSON: String? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil,
        rawData: Data? = nil, rawTitle: String = "", rawSkillHint: String = "unknown", dedupKey: String? = nil
    ) {
        guard let recorder = observabilityRecorder else { return }
        let trimmedFp = fp?.webTrimmed
        let fpOpt = (trimmedFp?.isEmpty == false) ? trimmedFp : nil
        let makeDraft: @Sendable (Int64?) -> ObsCaptureRunDraft = { rawId in
            ObsCaptureRunDraft(
                runId: runId, sourceUrl: sourceUrl, pageKind: pageKind, captureFingerprint: fpOpt,
                outcome: outcome, jsRetries: jsRetries, parseMs: parseMs, payloadBytes: payloadBytes,
                errorCode: code, errorDetail: detail, rawCaptureId: rawId, qualityJSON: qualityJSON,
                anomaliesJSON: anomaliesJSON, richnessAfter: richnessAfter, metaJSON: metaJSON
            )
        }
        var shouldPersistRaw = (databaseManager != nil && rawData != nil)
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
        } else { recorder.recordCaptureRun(makeDraft(nil)) }
    }

    private func recordContextFailure(
        _ ctx: CaptureRunContext, outcome: ObsCaptureOutcome, fp: String?, code: String?, detail: String?,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil, richnessAfter: Int? = nil,
        rawData: Data? = nil, title: String = "", skillHint: String = "unknown", dedupKey: String? = nil
    ) {
        recordFailureRun(
            runId: ctx.runId, sourceUrl: ctx.sourceUrl, pageKind: ctx.pageKind, fp: fp, outcome: outcome,
            jsRetries: ctx.jsRetries, parseMs: ctx.parseMs, payloadBytes: ctx.payloadBytes, code: code,
            detail: detail, qualityJSON: qualityJSON, anomaliesJSON: anomaliesJSON,
            richnessAfter: richnessAfter, metaJSON: ctx.makeMetaJSON(), rawData: rawData,
            rawTitle: title, rawSkillHint: skillHint, dedupKey: dedupKey
        )
    }

    private func recordCancelledCaptureRun(meta: ActiveAutoCaptureRunMeta, reason: String) {
        recordFailureRun(
            runId: meta.runId, sourceUrl: meta.sourceUrl, fp: meta.fingerprint, outcome: .cancelledSuperseded,
            payloadBytes: meta.payloadBytes, code: reason, detail: "Auto-capture parse task cancelled (\(reason)).",
            metaJSON: ObsCompactJSON.encodeDictionary(["trigger_source": meta.triggerSource])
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
        if notifyIncomplete, !key.hasPrefix("__anonymous:") {
            notifyAutoCaptureResult(fingerprint: key, status: "incomplete")
        }
    }

    private func cancelAllAutoCaptureParseTasks(notifyIncomplete: Bool, reason: String = "cancelled") {
        for key in Array(activeAutoCaptureParseTasks.keys) {
            cancelAutoCaptureParseTask(forKey: key, notifyIncomplete: notifyIncomplete, reason: reason)
        }
    }

    private func parseAutoCaptureFailureEvent(from body: Any) -> AutoCaptureFailureEvent? {
        if let str = body as? String, !(str.count < 8192 && str.contains("\"autoCaptureFailed\"")) { return nil }
        guard let dict = WebSharedJSON.decodeDict(from: body), (dict["event"] as? String) == "autoCaptureFailed" else { return nil }
        func str(_ key: String) -> String { (dict[key] as? String)?.webTrimmed ?? "" }
        let diagnostics: [String: Int] = (dict["diagnostics"] as? [String: Any])?.reduce(into: [:]) { acc, pair in
            if let count = WebSharedJSON.intValue(pair.value), count > 0 { acc[pair.key] = count }
        } ?? [:]
        let reason = str("reason")
        let url = str("url")
        return AutoCaptureFailureEvent(
            reason: reason.isEmpty ? "incomplete_exhausted" : reason,
            url: url.isEmpty ? (currentURL?.absoluteString ?? "") : url,
            pageKind: str("pageKind"), fingerprint: str("fingerprint"),
            retries: max(0, WebSharedJSON.intValue(dict["retries"]) ?? 0),
            triggerSource: str("trigger_source"), bridgeDiagnostics: diagnostics, detail: str("detail")
        )
    }

    private static func extractExplicitSourceFingerprint(from jsonString: String) -> String {
        let prefix = String(jsonString.prefix(512))
        guard let regex = explicitFingerprintRegex,
              let match = regex.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)),
              match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: prefix) else { return "" }
        let quoted = String(prefix[range])
        if let data = quoted.data(using: .utf8),
           let decoded = try? WebSharedJSON.decoder.decode(String.self, from: data) {
            return decoded.webTrimmed
        }
        return String(quoted.dropFirst().dropLast()).webTrimmed
    }

    private func handleAutoCaptureFailure(_ event: AutoCaptureFailureEvent) {
        let routeKey = Self.canonicalPrefetchRouteKey(for: URL(string: event.url) ?? currentURL)
        let cachedRaw: Data? = {
            if let last = lastAutoCapturePayloadForFailure,
               (!event.fingerprint.isEmpty && last.fingerprint == event.fingerprint)
                || (!routeKey.isEmpty && last.routeKey == routeKey) { return last.payloadData }
            var dict: [String: Any] = [
                "event": "autoCaptureFailed", "reason": event.reason, "url": event.url,
                "pageKind": event.pageKind, "fingerprint": event.fingerprint, "retries": event.retries,
            ]
            if !event.triggerSource.isEmpty { dict["trigger_source"] = event.triggerSource }
            if !event.bridgeDiagnostics.isEmpty { dict["diagnostics"] = event.bridgeDiagnostics }
            if !event.detail.isEmpty { dict["detail"] = event.detail }
            return try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        }()
        var meta: [String: String] = ["failure_reason": event.reason]
        if !event.triggerSource.isEmpty { meta["trigger_source"] = event.triggerSource }
        if !event.detail.isEmpty { meta["error_detail"] = String(event.detail.prefix(160)) }
        for (k, v) in event.bridgeDiagnostics where v > 0 { meta["bridge_\(k)"] = "\(v)" }
        let suffix = event.detail.isEmpty ? "" : ": \(event.detail)"
        let anomaly = CaptureQualityAnomaly(
            code: event.reason, severity: "error",
            message: "Auto-capture failed on route (\(event.reason), retries=\(event.retries))\(suffix)."
        )
        let pageKind = event.pageKind.isEmpty ? "unknown" : event.pageKind
        recordFailureRun(
            sourceUrl: event.url, pageKind: pageKind, fp: event.fingerprint, outcome: .incomplete,
            jsRetries: event.retries, payloadBytes: cachedRaw?.count ?? 0, code: event.reason,
            detail: anomaly.message, anomaliesJSON: ObsCompactJSON.encode([anomaly]),
            metaJSON: ObsCompactJSON.encodeDictionary(meta), rawData: cachedRaw, rawSkillHint: pageKind,
            dedupKey: "fail|\(routeKey)|\(event.fingerprint)|\(event.reason)"
        )
        onAutoCaptureFailed?(event)
    }

    private func decodeAutoCaptureBody(
        _ body: Any, runId: String, sourceUrl: String
    ) -> (data: Data, fingerprint: String)? {
        func fail(_ code: String, _ detail: String, fp: String = "", raw: String? = nil) -> (Data, String)? {
            let anomalies = ObsCompactJSON.encode([CaptureQualityAnomaly(code: code, severity: "error", message: detail)])
            recordFailureRun(
                runId: runId, sourceUrl: sourceUrl, fp: fp, outcome: .parseError,
                code: code, detail: detail, anomaliesJSON: anomalies, rawData: raw?.data(using: .utf8)
            )
            notifyIncompleteIfNeeded(fp)
            return nil
        }
        if let str = body as? String, let data = str.data(using: .utf8) {
            return (data, Self.extractExplicitSourceFingerprint(from: str))
        }
        guard let dict = body as? [String: Any] else {
            return fail("ipc_unsupported_body_type", "Auto-capture bridge message body has unsupported type: \(type(of: body)).")
        }
        let fp = (dict["source_fingerprint"] as? String)?.webTrimmed ?? ""
        guard JSONSerialization.isValidJSONObject(dict) else {
            return fail(
                "ipc_invalid_json_object", "Auto-capture bridge dictionary is not a valid JSON object.",
                fp: fp, raw: #"{"error":"invalid_json_object"}"#
            )
        }
        do { return (try JSONSerialization.data(withJSONObject: dict), fp) } catch {
            return fail(
                "ipc_envelope_serialization_failed",
                "Auto-capture bridge JSON serialization failed: \(error.localizedDescription)",
                fp: fp, raw: #"{"error":"ipc_serialization_failed"}"#
            )
        }
    }

    private func handleAutoCaptureMessage(_ body: Any) {
        if let failureEvent = parseAutoCaptureFailureEvent(from: body) { return handleAutoCaptureFailure(failureEvent) }
        let runId = UUID().uuidString.lowercased()
        let fallbackSourceUrl = currentURL?.absoluteString ?? ""
        guard let (payloadData, explicitFingerprint) = decodeAutoCaptureBody(body, runId: runId, sourceUrl: fallbackSourceUrl) else {
            return
        }
        let currentRouteKey = Self.canonicalPrefetchRouteKey(for: currentURL)
        lastAutoCapturePayloadForFailure = (currentRouteKey, explicitFingerprint, payloadData)
        autoCaptureParseGeneration &+= 1
        let generation = autoCaptureParseGeneration
        let taskKey = explicitFingerprint.isEmpty ? "__anonymous:\(generation)" : explicitFingerprint
        if let existingTask = activeAutoCaptureParseTasks.removeValue(forKey: taskKey) {
            let supersededMeta = activeAutoCaptureParseMeta.removeValue(forKey: taskKey)
            existingTask.cancel()
            if let supersededMeta { recordCancelledCaptureRun(meta: supersededMeta, reason: "superseded_by_newer_payload") }
        }
        activeAutoCaptureParseMeta[taskKey] = (generation, runId, fallbackSourceUrl, explicitFingerprint, payloadData.count, "auto_capture")
        let taskId = UUID()
        let task = Task { [weak self] in
            let parseResult: CaptureParseResult? = await Task.detached(priority: .userInitiated) {
                Task.isCancelled ? nil : KoolearnCaptureParser.parseWithDiagnostics(payloadData: payloadData)
            }.value
            guard let self else { return }
            self.teardownBox.removeTask(id: taskId)
            let isCurrent = (self.activeAutoCaptureParseMeta[taskKey]?.generation == generation)
            let activeMeta: ActiveAutoCaptureRunMeta? = isCurrent ? {
                self.activeAutoCaptureParseTasks.removeValue(forKey: taskKey)
                return self.activeAutoCaptureParseMeta.removeValue(forKey: taskKey)
            }() : nil
            let parsedOuter = parseResult?.outerFingerprint ?? ""
            let resolvedOuterFp = parsedOuter.isEmpty ? explicitFingerprint : parsedOuter
            if Task.isCancelled || !isCurrent {
                if isCurrent {
                    if let activeMeta { self.recordCancelledCaptureRun(meta: activeMeta, reason: "cancelled") }
                    self.notifyIncompleteIfNeeded(resolvedOuterFp)
                }
                return
            }
            guard let parseResult else {
                self.recordFailureRun(
                    runId: runId, sourceUrl: fallbackSourceUrl, fp: resolvedOuterFp, outcome: .parseError,
                    payloadBytes: payloadData.count, code: "parse_worker_empty_result",
                    detail: "Auto-capture parse worker returned no result.", rawData: payloadData,
                    dedupKey: "parse|\(currentRouteKey)|\(resolvedOuterFp)|empty"
                )
                return self.notifyIncompleteIfNeeded(resolvedOuterFp)
            }
            self.completeAutoCaptureParse(
                parseResult: parseResult, runId: runId, fallbackSourceUrl: fallbackSourceUrl,
                resolvedOuterFp: resolvedOuterFp, payloadData: payloadData
            )
        }
        activeAutoCaptureParseTasks[taskKey] = task
        teardownBox.insertTask(task, id: taskId)
    }

    private func completeAutoCaptureParse(
        parseResult: CaptureParseResult, runId: String, fallbackSourceUrl: String, resolvedOuterFp: String, payloadData: Data
    ) {
        let resolvedSourceUrl = parseResult.sourceUrl.isEmpty ? fallbackSourceUrl : parseResult.sourceUrl
        let routeKey = Self.canonicalPrefetchRouteKey(for: URL(string: resolvedSourceUrl) ?? currentURL)
        let resolvedFp = Self.captureFingerprint(for: parseResult.draft, fallback: resolvedOuterFp)
        lastAutoCapturePayloadForFailure = (routeKey, resolvedFp, payloadData)
        let runContext = CaptureRunContext(
            runId: runId, sourceUrl: resolvedSourceUrl, fingerprint: resolvedFp,
            triggerSource: parseResult.bridgeTelemetry?.triggerSource ?? "auto_capture",
            payloadData: payloadData, parseResult: parseResult
        )
        if parseResult.errorCode == "invalid_json" || parseResult.errorCode == "invalid_json_root" {
            let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(audit: nil, parseDiagnostics: parseResult.diagnostics)
            recordContextFailure(
                runContext, outcome: .parseError, fp: resolvedOuterFp, code: parseResult.errorCode,
                detail: parseResult.errorDetail, anomaliesJSON: anomalies, rawData: payloadData,
                dedupKey: "parse|\(routeKey)|\(resolvedOuterFp)|\(parseResult.errorCode ?? "invalid_json")"
            )
            return notifyIncompleteIfNeeded(resolvedOuterFp)
        }
        let info: (title: String, skillHint: String, kindLabel: String)
        switch parseResult.draft {
        case .objectiveTest(let o): info = (o.testName, o.skill.rawValue, "objective")
        case .writing(let w): info = (w.testName, "writing", "writing")
        case .speaking(let s): info = (s.topicTitle, "speaking", "speaking")
        case .snapshot(let snapshot):
            let audit = CaptureQualityAuditor.auditSnapshot(snapshot, richnessBefore: nil)
            let anomalies = KoolearnCaptureParser.mergeAnomaliesJSON(audit: audit, parseDiagnostics: parseResult.diagnostics)
            recordContextFailure(
                runContext, outcome: .incomplete, fp: resolvedOuterFp,
                code: parseResult.errorCode ?? "snapshot_fallback",
                detail: parseResult.errorDetail ?? "Auto-capture downgraded to raw snapshot.",
                qualityJSON: audit.qualityJSON, anomaliesJSON: anomalies, richnessAfter: audit.richnessScore,
                rawData: payloadData, title: snapshot.pageTitle, skillHint: snapshot.skillHint,
                dedupKey: "snap|\(routeKey)|\(resolvedOuterFp)"
            )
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
            return recordContextFailure(
                runContext, outcome: .parseError, fp: nil, code: "empty_fingerprint", detail: anomaly.message,
                anomaliesJSON: anomalies, rawData: payloadData, title: info.title, skillHint: info.skillHint,
                dedupKey: "emptyfp|\(routeKey)|\(info.skillHint)"
            )
        }
        scheduleProactiveMediaClone(for: parseResult.draft, dwellNanoseconds: 0)
        if let handlerWithContext = onAutoCaptureDetectedWithContext { handlerWithContext(parseResult.draft, resolvedFp, runContext) }
        else if let handler = onAutoCaptureDetected { handler(parseResult.draft, resolvedFp) }
        else {
            let kindPart = info.kindLabel == "objective" ? "" : "\(info.kindLabel) "
            let detail = "Auto-capture handler was not attached when \(kindPart)draft arrived."
            recordContextFailure(runContext, outcome: .incomplete, fp: resolvedFp, code: "no_auto_capture_handler", detail: detail)
            notifyAutoCaptureResult(fingerprint: resolvedFp, status: "incomplete")
        }
    }

    private func scheduleProactiveTask(dwellNanoseconds: UInt64, work: @escaping @Sendable () async -> Void) {
        let taskId = UUID()
        let task = Task(priority: .utility) { [weak self] in
            defer {
                self?.activeProactivePrefetchTasks.removeValue(forKey: taskId)
                self?.teardownBox.removeTask(id: taskId)
            }
            if dwellNanoseconds > 0 { try? await Task.sleep(nanoseconds: dwellNanoseconds) }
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
            return (url, kind)
        }
        guard !items.isEmpty else { return }
        let targetRouteKey = Self.canonicalPrefetchRouteKey(for: URL(string: sourceUrl) ?? currentURL)
        if !targetRouteKey.isEmpty && targetRouteKey != lastPrefetchRouteKey {
            cancelProactivePrefetchTasks()
            lastPrefetchRouteKey = targetRouteKey
        }
        let store = resolvedAttachmentStore()
        scheduleProactiveTask(dwellNanoseconds: 1_500_000_000) {
            await KoolearnMediaDownloader.prefetchMedia(urls: items, sourceUrl: sourceUrl, attachmentStore: store)
        }
    }

    private func scheduleProactiveMediaClone(for draft: CaptureDraft, dwellNanoseconds: UInt64 = 1_500_000_000) {
        let store = resolvedAttachmentStore()
        scheduleProactiveTask(dwellNanoseconds: dwellNanoseconds) {
            await KoolearnMediaDownloader.prefetchMediaFromDraft(draft, attachmentStore: store)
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
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        comps.fragment = nil
        let lowerPath = comps.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if lowerPath == "ielts/speak/answer" || (lowerPath.hasPrefix("ielts/speak/") && lowerPath.hasSuffix(".html")),
           let items = comps.queryItems {
            let volatile: Set<String> = ["questionno", "test", "test2", "tab"]
            let filtered = items.filter { !volatile.contains($0.name.lowercased()) }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        }
        return comps.string ?? url.absoluteString
    }

    // MARK: - Selection, Catalog Focus & Login State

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
        if webProcessTerminatedNeedsManualReload { webProcessTerminatedNeedsManualReload = false }
        activeSelectionClip = nil
        lastAutoCapturePayloadForFailure = nil
        cancelProactivePrefetchIfRouteChanged(to: url)
        explicitLoadGeneration &+= 1
        pendingURL = webView == nil ? url : nil
        webView?.load(URLRequest(url: url))
    }

    private func cancelCatalogFocus() {
        cancelManagedTask(.catalogFocus)
        pendingCatalogFocus = nil
    }

    private func scheduleCatalogFocusIfNeeded(in webView: WKWebView) {
        guard let focus = pendingCatalogFocus, let url = webView.url, Self.isAllowedPracticeURL(url),
              Self.normalizedCatalogFocusPath(for: url) == focus.targetPathPrefix else { return }
        let expectedNonce = focus.nonce
        let delaysNs: [UInt64] = [120_000_000, 320_000_000, 520_000_000, 800_000_000, 1_200_000_000]
        let script = Self.buildCatalogFocusScript(focus: focus)
        scheduleManagedTask(.catalogFocus) { [weak self, weak webView] in
            for delayNs in delaysNs {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, let webView,
                      self.pendingCatalogFocus?.nonce == expectedNonce else { return }
                guard let activeURL = webView.url,
                      Self.normalizedCatalogFocusPath(for: activeURL) == focus.targetPathPrefix else { break }
                let status = (try? await webView.evaluateJavaScript(script)) as? String
                guard !Task.isCancelled, self.pendingCatalogFocus?.nonce == expectedNonce else { return }
                if status == "done" { break }
            }
            if self?.pendingCatalogFocus?.nonce == expectedNonce { self?.pendingCatalogFocus = nil }
        }
    }

    private static func normalizedCatalogFocusPath(for url: URL) -> String? {
        let lower = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for kind in ["listen", "read", "write", "speak"]
        where lower == "ielts/practice/\(kind)" || lower.hasPrefix("ielts/practice/\(kind)-") { return "/ielts/practice/\(kind)" }
        return nil
    }

    private static func sameNormalizedURL(_ lhs: URL, _ rhs: URL) -> Bool {
        let trim = CharacterSet(charactersIn: "/")
        return (lhs.host?.lowercased() ?? "") == (rhs.host?.lowercased() ?? "") && (lhs.query ?? "") == (rhs.query ?? "")
            && lhs.path.lowercased().trimmingCharacters(in: trim) == rhs.path.lowercased().trimmingCharacters(in: trim)
    }

    private static func buildCatalogFocusScript(focus: PendingCatalogFocus) -> String {
        let b = focus.book.map(String.init) ?? "null"
        let t = focus.test.map(String.init) ?? "null"
        let k = focus.task.map(String.init) ?? "null"
        return """
        (() => { try {
          const host = String((window.location && window.location.hostname) || "").toLowerCase();
          if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return "done";
          const targetBook = \(b), targetTest = \(t), targetTask = \(k);
          const norm = (s) => String(s || "").replace(/\\s+/g, " ").trim();
          const isVis = (el) => { if (!el || typeof el.getBoundingClientRect !== "function") return false; const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
          const isAct = (el) => { if (!el) return false; const c = String(el.className || ""); return c.indexOf("active") !== -1 || c.indexOf("Active") !== -1 || (el.getAttribute && el.getAttribute("aria-selected") === "true"); };
          const root = document.querySelector('[class*="style_practice-list__"], [class*="style_home-wrapper-left__"], #__next') || document.body;
          if (!root) return "waiting";
          const btnSel = '[class*="style_search-btn__"], [class*="style_category-btn-item__"], [class*="style_nav-item__"], button, a';
          if (targetBook !== null) {
            const bookRe = new RegExp("^(?:剑桥(?:雅思)?|剑雅|剑|cambridge(?:\\\\s+ielts)?|c)\\\\s*0*" + targetBook + "$", "i");
            const btn = Array.from(root.querySelectorAll(btnSel)).find((el) => isVis(el) && bookRe.test(norm(el.textContent)));
            if (!btn) return "waiting";
            if (!isAct(btn) && !isAct(btn.parentElement)) { btn.click(); return "clicked_book"; }
          }
          if (targetTask !== null) {
            const taskRe = targetTask === 1 ? /^(?:task\\s*1|t1|小作文)$/i : /^(?:task\\s*2|t2|大作文)$/i;
            const taskBtn = Array.from((root.querySelector('[class*="style_container-search-write__"]') || root).querySelectorAll(btnSel)).find((el) => isVis(el) && taskRe.test(norm(el.textContent)));
            if (taskBtn && !isAct(taskBtn) && !isAct(taskBtn.parentElement)) { taskBtn.click(); return "clicked_task"; }
          }
          if (targetTest === null && targetTask === null) return "done";
          const tbl = root.querySelector('[class*="style_container-table-"], [class*="style_write-task-table__"], [class*="style_practice-list__"]') || root;
          const cands = Array.from(tbl.querySelectorAll('[class*="style_question-item__"], [class*="style_question-item-vip__"], [class*="style_table-item__"], [class*="style_list-item__"], tr, li, h2, h3, h4, [class*="style_title__"], [class*="style_test-"]')).filter((el) => { if (!isVis(el)) return false; const x = norm(el.textContent); return x.length > 0 && x.length <= 260; });
          const testRe = targetTest !== null ? new RegExp("(?:\\\\btest\\\\s*0*" + targetTest + "\\\\b|\\\\bc0*" + (targetBook || "\\\\d+") + "[-_\\\\s]*t0*" + targetTest + "\\\\b)", "i") : null;
          const taskRe2 = targetTask !== null ? (targetTask === 1 ? /(?:\\btask\\s*1\\b|[-_\\s]t1\\b|小作文)/i : /(?:\\btask\\s*2\\b|[-_\\s]t2\\b|大作文)/i) : null;
          const best = (testRe && taskRe2 ? cands.find((el) => { const x = norm(el.textContent); return testRe.test(x) && taskRe2.test(x); }) : null) || (testRe ? cands.find((el) => testRe.test(norm(el.textContent))) : null) || (taskRe2 ? cands.find((el) => taskRe2.test(norm(el.textContent))) : null);
          if (best) { best.scrollIntoView({ behavior: "smooth", block: "center" }); return "done"; }
          return "waiting";
        } catch (_) { return "done"; } })();
        """
    }

    private func applyPureModeToWebView(_ enabled: Bool) {
        if !enabled { activeSelectionClip = nil }
        guard let webView else { return }
        let ucc = webView.configuration.userContentController
        installUserScripts(on: ucc, pureModeEnabled: enabled)
        lastSyncedPureMode = (navigationGeneration, webView.url, enabled)
        webView.evaluateJavaScript(KoolearnPurifier.togglePureModeJS(enabled: enabled), completionHandler: nil)
        if enabled {
            attachPureModeRuleListIfNeeded(to: webView)
            if let url = webView.url { _ = redirectMarketingEntryIfNeeded(url: url, in: webView, checkThrottle: false) }
        } else { ucc.removeAllContentRuleLists() }
    }

    private func handleLoginStateMessage(_ body: Any) {
        guard let dict = WebSharedJSON.decodeDict(from: body) else { return }
        let confidence = KoolearnLoginSignalConfidence(rawValue: (dict["confidence"] as? String) ?? "") ?? .none
        let settled = applyLoginStateSignal(
            loggedIn: dict["logged_in"] as? Bool, confidence: confidence,
            isFinalCheck: false, awaitingLogin: isAwaitingLoginCompletion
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
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, let wv,
                  self.isAwaitingLoginCompletion, self.isEffectiveWebViewVisible else { return }
            self.scheduleLoginStateChecks(in: wv, awaitingLogin: true)
        }
    }

    @discardableResult
    internal func applyLoginStateSignal(
        loggedIn: Bool?, confidence: KoolearnLoginSignalConfidence,
        isFinalCheck: Bool = false, awaitingLogin: Bool = false
    ) -> Bool {
        let currentGen = navigationGeneration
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
            return true
        }
        func confirmLoggedOut() -> Bool {
            commit(false)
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
               loginAuthConfirmedValue == true { return true }
            return confirmLoggedOut()
        case .domSidebarLogout:
            guard loggedIn == false else { return false }
            if loginAuthConfirmedGeneration == currentGen, loginAuthConfirmedValue == true { return true }
            if isFinalCheck {
                commit(false)
                return true
            }
            return false
        case .none:
            if isFinalCheck && !hasResolvedLoginState { hasResolvedLoginState = true }
            return false
        }
    }

    private func scheduleLoginStateChecks(in webView: WKWebView, awaitingLogin: Bool = false) {
        cancelManagedTask(.loginState)
        guard let url = webView.url, Self.isAllowedPracticeURL(url) else { return }
        let expectedGen = navigationGeneration
        let delays: [UInt64] = awaitingLogin
            ? [0, 600_000_000, 1_200_000_000, 1_700_000_000]
            : [250_000_000, 750_000_000, 1_300_000_000, 1_700_000_000]
        scheduleManagedTask(.loginState) { [weak self, weak webView] in
            for (index, delayNs) in delays.enumerated() {
                if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                guard !Task.isCancelled, let self, self.isEffectiveWebViewVisible,
                      let activeWV = self.webView ?? webView else { return }
                let alreadySettled: Bool
                if awaitingLogin {
                    alreadySettled = self.loginAuthConfirmedGeneration == expectedGen
                        && self.loginAuthConfirmedValue == true
                } else {
                    alreadySettled = self.loginAuthConfirmedGeneration == expectedGen
                        && self.loginAuthConfirmedValue != nil
                }
                if alreadySettled { return }
                if await self.refreshLoginState(in: activeWV, isFinalCheck: index == delays.count - 1, awaitingLogin: awaitingLogin) {
                    return
                }
            }
        }
    }

    @discardableResult
    private func refreshLoginState(
        in webView: WKWebView, isFinalCheck: Bool = false, awaitingLogin: Bool = false
    ) async -> Bool {
        let script = """
        (() => {
          const host = String((window.location && window.location.hostname) || "").toLowerCase();
          if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return JSON.stringify({ logged_in: null, confidence: "none" });
          if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.detectLoginState === "function") return JSON.stringify(window.__ieltsWorkbenchBridge.detectLoginState());
          \(Self.isSiteHiddenJSSnippet)
          const hasVisible = (sel) => Array.from(document.querySelectorAll(sel)).some((el) => !isSiteHidden(el));
          if (hasVisible('[class*="personal-center__"], [class*="personal-info__"], [class*="user-panel-login__"], [class*="practice-list-login__"], [class*="user-header-name__"], [class*="UserInfo_isLogin__"], [class*="UserInfo_user-name__"]')) return JSON.stringify({ logged_in: true, confidence: "dom_positive" });
          if (hasVisible('[class*="login-box__"] [class*="placeholder__"], [class*="style_header-wrap__"] [class*="style_placeholder__"]')) return JSON.stringify({ logged_in: null, confidence: "none" });
          if (hasVisible('[class*="button-ieltsLogin__"], [class*="button-Login__"]')) return JSON.stringify({ logged_in: false, confidence: "dom_header_logout" });
          if (hasVisible('.user-login-btn, [class*="UserInfo_login__"], [class*="style_no-login-warp__"]')) return JSON.stringify({ logged_in: false, confidence: "dom_sidebar_logout" });
          return JSON.stringify({ logged_in: null, confidence: "none" });
        })();
        """
        let rawJSON = (try? await webView.evaluateJavaScript(script)) as? String
        let dict = rawJSON.flatMap(WebSharedJSON.decodeDict(from:))
        let confidence = dict.flatMap { KoolearnLoginSignalConfidence(rawValue: ($0["confidence"] as? String) ?? "") } ?? .none
        return applyLoginStateSignal(
            loggedIn: dict?["logged_in"] as? Bool, confidence: confidence,
            isFinalCheck: isFinalCheck, awaitingLogin: awaitingLogin
        )
    }

    private func installUserScripts(on ucc: WKUserContentController, pureModeEnabled: Bool) {
        ucc.removeAllUserScripts()
        if let bridgeScript = Self.cachedCaptureBridgeUserScript { ucc.addUserScript(bridgeScript) }
        ucc.addUserScript(KoolearnPurifier.makeStyleUserScript(initiallyEnabled: pureModeEnabled))
        ucc.addUserScript(KoolearnPurifier.makeObserverUserScript(initiallyEnabled: pureModeEnabled))
    }

    private func ensureCompiledRuleList() async -> WKContentRuleList? {
        if let compiledRuleList { return compiledRuleList }
        if let existingTask = ruleListLoadTask { return await existingTask.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            guard let list = try? await AdBlockRules.loadOrCompileRuleList() else { return nil }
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

    private func handleObservedURLChange(_ value: URL?, in wv: WKWebView?) {
        let previousURL = currentURL
        if previousURL != value {
            if activeSelectionClip != nil { activeSelectionClip = nil }
            cancelProactivePrefetchIfRouteChanged(to: value)
            currentURL = value
            if Self.isKoolearnLogoutURL(value) {
                applyLoginStateSignal(loggedIn: false, confidence: .authoritative)
            } else if !(wv?.isLoading ?? false) {
                let sameOrigin = value.map {
                    Self.isAllowedPracticeURL($0) && previousURL?.host?.lowercased() == $0.host?.lowercased()
                } ?? false
                if !(sameOrigin && loginAuthConfirmedValue == true) {
                    loginAuthConfirmedGeneration = 0
                    loginAuthConfirmedValue = nil
                }
                if let wv { syncHighlightsIfNeeded(in: wv, for: value) }
            }
            if let wv, let value, Self.isAutoCaptureResultURL(value) || Self.isAutoCaptureResultURL(previousURL) {
                syncBridgeRouteFromHost(in: wv, url: value)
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
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw KoolearnWebError.captureEvaluationFailed("页面抓取超时（10 秒），请刷新页面后重试。")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private static func clampZoom(_ z: Double) -> Double { z.isFinite ? ((min(max(z, minZoom), maxZoom) * 10.0).rounded() / 10.0) : 1.0 }

    private static func jsStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arr = String(data: data, encoding: .utf8), arr.count >= 2 { return String(arr.dropFirst().dropLast()) }
        let esc = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(esc)\""
    }

    // MARK: - Static URL, Allowlist, Tab & Resource Helpers

    nonisolated public static func isAllowedPracticeHost(_ host: String) -> Bool {
        ["ielts.koolearn.com", "liuxue.koolearn.com"].contains(host.webLowerTrimmed)
    }

    nonisolated internal static func isAllowedPracticeURL(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host.map(isAllowedPracticeHost) == true
    }

    nonisolated public static func isKoolearnLogoutURL(_ url: URL?) -> Bool {
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), host == "koolearn.com" || host.hasSuffix(".koolearn.com") else { return false }
        return url.path.lowercased().contains("/logout")
    }

    nonisolated public static func parsePlanTaskTarget(_ rawPath: String) -> PlanTaskTarget {
        PlanTaskTarget.parse(rawPath, allowedExternalHostCheck: isAllowedPracticeHost)
    }

    nonisolated public static func resolvedPracticePath(for target: PlanTaskPracticeTarget) -> String {
        if let explicit = target.explicitPath?.webTrimmed, !explicit.isEmpty { return explicit }
        if target.entry == .mock { return "/ielts/newmock/" }
        if target.entry == .zhenjing {
            return target.skill == .speaking ? "/ielts/practice/practical/speak/" : "/ielts/practice/practical/write/"
        }
        let slug: [Skill: String] = [.listening: "listen", .reading: "read", .writing: "write", .speaking: "speak"]
        return "/ielts/practice/\(target.skill.flatMap { slug[$0] } ?? "listen")/"
    }

    nonisolated private static func inferredTab(for url: URL?) -> KoolearnPracticeTab {
        guard let path = url?.path.lowercased() else { return .cambridge }
        if path.contains("/ielts/practice/practical") { return .zhenjing }
        return (path.contains("/mock") || path.contains("/newmock") || path.contains("/paper")) ? .mock : .cambridge
    }

    internal static func shouldGrantMediaCapture(protocol scheme: String, host: String, type: WKMediaCaptureType) -> Bool {
        type == .microphone && scheme.lowercased() == "https" && isAllowedPracticeHost(host)
    }

    internal static func shouldRedirectMarketingEntry(url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if host == "ielts.koolearn.com" { return path.isEmpty || path == "index" || path == "index.html" }
        return host == "liuxue.koolearn.com" && (path == "ielts" || path == "ielts/practice")
    }

    nonisolated private static func resolveTargetURL(for path: String) -> URL {
        let fallback = KoolearnPracticeTab.cambridge.url
        let trimmed = path.webTrimmed
        guard !trimmed.isEmpty else { return fallback }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return URL(string: trimmed).flatMap { isAllowedPracticeURL($0) ? $0 : nil } ?? fallback
        }
        let norm = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        let lowerNorm = norm.lowercased()
        guard norm != "/", lowerNorm.hasPrefix("/ielts/") || lowerNorm == "/ielts" else { return fallback }
        return URL(string: norm, relativeTo: WebSharedJSON.defaultKoolearnOriginURL)?.absoluteURL ?? fallback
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
          let b64 = \(jsStringLiteral(base64)), started = false;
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
            Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent(vb)) },
            Bundle(url: Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent(vb)), Bundle.main,
        ].compactMap { $0 } + Bundle.allBundles
        return loadResourceData(bundles: bundles, name: "Geist[wght]", ext: "ttf", subdirs: ["Fonts", "Resources/Fonts", nil])?
            .base64EncodedString()
    }

    private static func loadCaptureBridgeSourceFromDisk() -> String? {
        let bundles = [
            Bundle.module, Bundle.main,
            Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("IELTSWorkbench_IELTSWeb.bundle")) },
        ].compactMap { $0 }
        return loadResourceData(bundles: bundles, name: "KoolearnCaptureBridge", ext: "js").flatMap { String(data: $0, encoding: .utf8) }
    }
}

// MARK: - Leak-Safe Teardown, Weak Proxies, Focus WebView & Delegates

private final class WebViewTeardownBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var observations: [NSKeyValueObservation] = []
    private weak var webView: WKWebView?
    private var messageNames: [String] = []
    private var cookieObserver: WeakCookieStoreObserver?

    func insertTask(_ task: Task<Void, Never>, id: UUID) { lock.withLock { tasks[id] = task } }
    func removeTask(id: UUID) { lock.withLock { _ = tasks.removeValue(forKey: id) } }
    func setObservations(_ next: [NSKeyValueObservation]) { lock.withLock { observations = next } }

    func register(webView: WKWebView, messageNames: [String], cookieObserver: WeakCookieStoreObserver? = nil) {
        lock.withLock {
            self.webView = webView
            self.messageNames = messageNames
            self.cookieObserver = cookieObserver
        }
    }

    private func drainState() -> ([Task<Void, Never>], [NSKeyValueObservation], WKWebView?, [String], WeakCookieStoreObserver?) {
        lock.withLock {
            let snap = (Array(tasks.values), observations, webView, messageNames, cookieObserver)
            tasks.removeAll()
            observations.removeAll()
            webView = nil
            messageNames.removeAll()
            cookieObserver = nil
            return snap
        }
    }

    func clear(cancellingTasks: Bool = false) {
        let pendingTasks = drainState().0
        if cancellingTasks { pendingTasks.forEach { $0.cancel() } }
    }

    @MainActor
    static func detachHandlers(from wv: WKWebView, messageNames: [String], cookieObserver: WeakCookieStoreObserver?) {
        let ucc = wv.configuration.userContentController
        messageNames.forEach { ucc.removeScriptMessageHandler(forName: $0) }
        if let cookieObserver { wv.configuration.websiteDataStore.httpCookieStore.remove(cookieObserver) }
        wv.navigationDelegate = nil
        wv.uiDelegate = nil
    }

    func cleanUpOnDealloc() {
        let (pendingTasks, obs, wv, names, cookieObs) = drainState()
        pendingTasks.forEach { $0.cancel() }
        obs.forEach { $0.invalidate() }
        if let wv { Task { @MainActor in Self.detachHandlers(from: wv, messageNames: names, cookieObserver: cookieObs) } }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var controller: KoolearnWebController?
    init(controller: KoolearnWebController) { self.controller = controller }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        controller?.handleScriptMessage(name: message.name, body: message.body)
    }
}

private final class WeakCookieStoreObserver: NSObject, WKHTTPCookieStoreObserver {
    private weak var controller: KoolearnWebController?
    init(controller: KoolearnWebController) { self.controller = controller }
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { controller?.handleCookiesDidChange() }
}

private final class KoolearnFocusWebView: WKWebView {
    private typealias LookupMenuPayload = (clickPoint: NSPoint, fallbackTerm: String?)
    weak var controller: KoolearnWebController?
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
        let clickPoint = convert(event.locationInWindow, from: nil)
        let selectionIds: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierSearchWeb"]
        let hasWebKitSelectionItem = menu.items.contains { selectionIds.contains($0.identifier?.rawValue ?? "") }

        for idx in menu.items.indices.reversed() where menu.items[idx].identifier?.rawValue == "WKMenuItemIdentifierLookUp" {
            let item = menu.items[idx]
            let replacement = makeMenuItem(title: item.title, action: #selector(handleLocalDictionaryLookUpMenuItem(_:)))
            replacement.identifier = NSUserInterfaceItemIdentifier("IELTSLocalDictionaryLookUp")
            let fallbackTerm = LocalDictionaryFormatter.extractTermFromLookupMenuTitle(item.title)
            replacement.representedObject = (clickPoint, fallbackTerm) as LookupMenuPayload
            menu.removeItem(at: idx)
            menu.insertItem(replacement, at: idx)
        }

        guard controller.isPureModeEnabled else { return }

        let hasSelection = controller.activeSelectionClip != nil || hasWebKitSelectionItem
        let hasHighlights = controller.selectionState.pageHighlightCount > 0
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
        controller?.triggerLocalDictionaryLookupFromContextMenu(
            clickPoint: payload?.clickPoint ?? NSPoint(x: bounds.midX, y: bounds.midY), fallbackTerm: payload?.fallbackTerm
        )
    }
    @objc private func handleQuickSaveSelectionMenuItem(_ sender: Any?) { controller?.triggerQuickSaveSelectionFromContextMenu() }
    @objc private func handleHighlightSelectionMenuItem(_ sender: Any?) { controller?.highlightCurrentSelection() }
    @objc private func handleRemoveHighlightMenuItem(_ sender: Any?) { controller?.removeHighlightsInCurrentSelection() }
    @objc private func handleClearPageHighlightsMenuItem(_ sender: Any?) { controller?.clearPageHighlights() }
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
        if let controller, isMain, KoolearnWebController.isKoolearnLogoutURL(navigationAction.request.url) {
            controller.applyLoginStateSignal(loggedIn: false, confidence: .authoritative)
        }
        if let controller, controller.isPureModeEnabled, isMain,
           KoolearnWebController.shouldRedirectMarketingEntry(url: navigationAction.request.url),
           controller.allowMarketingRedirect() {
            decisionHandler(.cancel)
            return controller.selectTab(.cambridge)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { controller?.handleNavigationCommitted(in: webView) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { controller?.handleNavigationFinished(in: webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { handleFail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { handleFail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { controller?.handleWebContentProcessTerminated(in: webView) }

    private func handleFail(_ error: Error) {
        let nsError = error as NSError
        controller?.handleNavigationFailed(cancelled: nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
    }

    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        guard KoolearnWebController.shouldGrantMediaCapture(protocol: origin.protocol, host: origin.host, type: type) else {
            return decisionHandler(.deny)
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: decisionHandler(.grant)
        case .notDetermined:
            Task { @MainActor in decisionHandler(await AVCaptureDevice.requestAccess(for: .audio) ? .grant : .deny) }
        default: decisionHandler(.deny)
        }
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil || !(navigationAction.targetFrame?.isMainFrame ?? true) {
            webView.load(navigationAction.request)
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
