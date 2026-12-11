import Foundation
import IELTSData
import WebKit

internal enum AdBlockRules {
    private static let logger = ObsLog.logger(category: "AdBlockRules")
    private static let identifier = "com.ieltsworkbench.koolearn.adblock.v3"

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

    private static let rulesJSON: String = {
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

    @MainActor private static var cachedRuleList: WKContentRuleList?
    @MainActor private static var inFlightTask: Task<WKContentRuleList?, Never>?

    @MainActor
    static func loadOrCompileRuleList(observabilityRecorder: ObservabilityRecorder? = nil) async -> WKContentRuleList? {
        if let cachedRuleList { return cachedRuleList }
        if let inFlightTask { return await inFlightTask.value }
        let recorder = observabilityRecorder
        func recordHealth(_ id: String, _ event: String, extra: [String: String] = [:]) {
            var meta = extra
            meta["event"] = event
            meta["rule_id"] = identifier
            recorder?.recordUIEvent(type: .webHealth, entityType: "adblock", entityId: id, meta: meta)
        }
        guard let store = WKContentRuleListStore.default() else {
            logger.error("WKContentRuleListStore.default() unavailable (rule_id=\(identifier, privacy: .public))")
            recordHealth("rule_store_unavailable", "adblock_rule_store_unavailable")
            return nil
        }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            let lookup: (list: WKContentRuleList?, error: Error?) = await withCheckedContinuation { cont in
                store.lookUpContentRuleList(forIdentifier: identifier) { cont.resume(returning: ($0, $1)) }
            }
            if let stored = lookup.list {
                cachedRuleList = stored
                return stored
            }
            var lookupErrMeta: [String: String] = [:]
            if let err = lookup.error {
                let ns = err as NSError
                let desc = ObsSanitizer.sanitizeText(err.localizedDescription, maxLength: 200)
                lookupErrMeta["lookup_error_domain"] = ns.domain
                lookupErrMeta["lookup_error_code"] = "\(ns.code)"
                if ns.domain == WKErrorDomain && ns.code == WKError.contentRuleListStoreLookUpFailed.rawValue {
                    logger.info("AdBlock rule list cache miss; compiling (rule_id=\(identifier, privacy: .public), code=\(ns.code))")
                } else {
                    logger.error("AdBlock rule list lookup failed (rule_id=\(identifier, privacy: .public), domain=\(ns.domain, privacy: .public), code=\(ns.code)): \(desc, privacy: .public)")
                    recordHealth("adblock_lookup_failed", "adblock_lookup_failed", extra: ["error_domain": ns.domain, "error_code": "\(ns.code)", "error_detail": desc])
                }
            }
            let compiled: (list: WKContentRuleList?, error: Error?) = await withCheckedContinuation { cont in
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON) { cont.resume(returning: ($0, $1)) }
            }
            if let err = compiled.error {
                let ns = err as NSError
                let desc = ObsSanitizer.sanitizeText(err.localizedDescription, maxLength: 200)
                logger.error("AdBlock rule list compile failed (rule_id=\(identifier, privacy: .public), domain=\(ns.domain, privacy: .public), code=\(ns.code)): \(desc, privacy: .public)")
                lookupErrMeta["error_domain"] = ns.domain
                lookupErrMeta["error_code"] = "\(ns.code)"
                lookupErrMeta["error_detail"] = desc
                recordHealth("adblock_compile_failed", "adblock_compile_failed", extra: lookupErrMeta)
                recorder?.recordRecentError(source: "adblock", code: "\(ns.domain):\(ns.code)", message: "Failed to compile AdBlock rule list \(identifier): \(desc)")
            } else if compiled.list == nil {
                logger.error("AdBlock rule list compile returned nil without error (rule_id=\(identifier, privacy: .public))")
                recordHealth("adblock_compile_nil", "adblock_compile_nil", extra: lookupErrMeta)
            }
            if let resolved = compiled.list { cachedRuleList = resolved }
            return compiled.list
        }
        inFlightTask = task
        defer { inFlightTask = nil }
        return await task.value
    }
}
