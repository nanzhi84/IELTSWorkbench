import Foundation
import WebKit

public enum AdBlockRulesError: Error, LocalizedError, Sendable {
    case storeUnavailable
    case compilationReturnedNil

    public var errorDescription: String? {
        switch self {
        case .storeUnavailable: return "WKContentRuleListStore.default() is unavailable."
        case .compilationReturnedNil: return "WKContentRuleListStore compiled without returning a rule list."
        }
    }
}

/// Validated WebKit Content Blocker rule set for Koolearn Practice Studio.
/// Avoids regex disjunctions (`|`), which WebKit `WKContentRuleListStore` rejects.
public enum AdBlockRules {
    public static let identifier = "com.ieltsworkbench.koolearn.adblock.v3"

    private static let blockSpecs: [String] = [
        #"*.meiqia\.com/"#, #"*.meiqiacloud\.com/"#, #"*.easemob\.com/"#, #"*.googletagmanager\.com/"#,
        #"*.google-analytics\.com/"#, #"*.doubleclick\.net/"#, #"*.googlesyndication\.com/"#, #"*.googleadservices\.com/"#,
        #"adservice\.google\.com/"#, #"s\.union\.360\.cn/"#, #"e\.so\.com/"#, #"hm\.baidu\.com/"#,
        #"*.giocdn\.com/"#, #"*.growingio\.com/"#, #"*.bonree\.com/"#,
        #"static\.koocdn\.com/project/teach/[^/]+/common/plus-helping/"#,
        #"daxueui-cos\.koocdn\.com/bonree/BonreeSDK_JS\.min\.js"#,
        #"images\.koolearn\.com/shark/project/gtm/chuguo-GTM\.js"#,
        #"daxueui-cos\.koocdn\.com/common-library/gio-report\.js"#,
        #"daxueui-cos\.koocdn\.com/common-library/behavior-report\.js"#,
        #"cmp\.koolearn\.com/api/report/"#, #"static\.koocdn\.com/project/common/quick-pay/"#,
    ]

    private static let allowSpecs: [String] = [
        #"*.geetest\.com/"#, #"*.xdf\.cn/"#, #"*.weixin\.qq\.com/"#, #"*.wx\.qq\.com/"#,
        #"ielts\.koolearn\.com/"#, #"liuxue\.koolearn\.com/"#, #"login\.koolearn\.com/"#, #"i\.koolearn\.com/"#,
        #"gnode\.koolearn\.com/"#, #"www\.koolearn\.com/"#, #"daxueui-cos\.koocdn\.com/common/dxlogin/"#,
        #"images\.koolearn\.com/shark/project/chuguo-error/"#,
        #"daxueui-oss\.koocdn\.com/chuguo/liuxue2/static/js/tool\.js"#,
    ]

    private static let postAllowBlockSpecs: [String] = [#"rumlol\.staff\.xdf\.cn/"#]

    public static let rulesJSON: String = {
        func urlFilter(_ spec: String) -> String {
            spec.hasPrefix("*.") ? #"^https?://([^/]+\.)?"# + spec.dropFirst(2) : "^https?://" + spec
        }
        func blockRule(_ spec: String) -> [String: Any] {
            ["trigger": ["url-filter": urlFilter(spec), "if-domain": ["*koolearn.com"]], "action": ["type": "block"]]
        }
        func allowRule(_ spec: String) -> [String: Any] {
            ["trigger": ["url-filter": urlFilter(spec)], "action": ["type": "ignore-previous-rules"]]
        }
        let rules = blockSpecs.map(blockRule) + allowSpecs.map(allowRule) + postAllowBlockSpecs.map(blockRule)
        let data = try! JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }()

    @MainActor private static var cachedDefaultRuleList: WKContentRuleList?
    @MainActor private static var inFlightDefaultRuleListTask: Task<WKContentRuleList, Error>?

    @MainActor
    public static func compileRuleList(store: WKContentRuleListStore? = nil) async throws -> WKContentRuleList {
        guard let targetStore = store ?? WKContentRuleListStore.default() else {
            throw AdBlockRulesError.storeUnavailable
        }
        let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            targetStore.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON) { list, error in
                if let error { continuation.resume(throwing: error) }
                else if let list { continuation.resume(returning: list) }
                else { continuation.resume(throwing: AdBlockRulesError.compilationReturnedNil) }
            }
        }
        if store == nil { cachedDefaultRuleList = compiled }
        return compiled
    }

    @MainActor
    public static func loadOrCompileRuleList(store: WKContentRuleListStore? = nil) async throws -> WKContentRuleList {
        if let targetStore = store {
            if let cached = await lookUpRuleList(in: targetStore) { return cached }
            return try await compileRuleList(store: targetStore)
        }
        if let cached = cachedDefaultRuleList { return cached }
        if let inFlight = inFlightDefaultRuleListTask { return try await inFlight.value }
        guard let targetStore = WKContentRuleListStore.default() else {
            throw AdBlockRulesError.storeUnavailable
        }
        let task = Task<WKContentRuleList, Error> { @MainActor in
            if let stored = await lookUpRuleList(in: targetStore) {
                cachedDefaultRuleList = stored
                return stored
            }
            return try await compileRuleList(store: nil)
        }
        inFlightDefaultRuleListTask = task
        defer { inFlightDefaultRuleListTask = nil }
        return try await task.value
    }

    @MainActor
    private static func lookUpRuleList(in store: WKContentRuleListStore) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in continuation.resume(returning: list) }
        }
    }
}
