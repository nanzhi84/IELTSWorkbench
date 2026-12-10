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
        guard let store = WKContentRuleListStore.default() else {
            logger.error("WKContentRuleListStore.default() unavailable (rule_id=\(identifier, privacy: .public))")
            observabilityRecorder?.recordUIEvent(
                type: .webHealth, entityType: "adblock", entityId: "rule_store_unavailable",
                meta: ["event": "adblock_rule_store_unavailable", "rule_id": identifier]
            )
            return nil
        }
        let recorder = observabilityRecorder
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            let lookup: (list: WKContentRuleList?, error: Error?) = await withCheckedContinuation { cont in
                store.lookUpContentRuleList(forIdentifier: identifier) { list, error in
                    cont.resume(returning: (list, error))
                }
            }
            let resolved: WKContentRuleList?
            if let stored = lookup.list {
                resolved = stored
            } else {
                var lookupErrMeta: [String: String] = [:]
                if let lookupError = lookup.error {
                    let nsErr = lookupError as NSError
                    let desc = ObsSanitizer.sanitizeText(lookupError.localizedDescription, maxLength: 200)
                    let isExpectedMiss = (nsErr.domain == WKErrorDomain
                        && nsErr.code == WKError.contentRuleListStoreLookUpFailed.rawValue)
                    lookupErrMeta["lookup_error_domain"] = nsErr.domain
                    lookupErrMeta["lookup_error_code"] = "\(nsErr.code)"
                    if isExpectedMiss {
                        logger.info(
                            "AdBlock rule list cache miss; compiling (rule_id=\(identifier, privacy: .public), code=\(nsErr.code))"
                        )
                    } else {
                        logger.error(
                            "AdBlock rule list lookup failed (rule_id=\(identifier, privacy: .public), domain=\(nsErr.domain, privacy: .public), code=\(nsErr.code)): \(desc, privacy: .public)"
                        )
                        recorder?.recordUIEvent(
                            type: .webHealth, entityType: "adblock", entityId: "adblock_lookup_failed",
                            meta: [
                                "event": "adblock_lookup_failed",
                                "rule_id": identifier,
                                "error_domain": nsErr.domain,
                                "error_code": "\(nsErr.code)",
                                "error_detail": desc,
                            ]
                        )
                    }
                }
                let compiled: (list: WKContentRuleList?, error: Error?) = await withCheckedContinuation { cont in
                    store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON) { list, error in
                        cont.resume(returning: (list, error))
                    }
                }
                if let compileError = compiled.error {
                    let nsErr = compileError as NSError
                    let desc = ObsSanitizer.sanitizeText(compileError.localizedDescription, maxLength: 200)
                    logger.error(
                        "AdBlock rule list compile failed (rule_id=\(identifier, privacy: .public), domain=\(nsErr.domain, privacy: .public), code=\(nsErr.code)): \(desc, privacy: .public)"
                    )
                    var meta = lookupErrMeta
                    meta["event"] = "adblock_compile_failed"
                    meta["rule_id"] = identifier
                    meta["error_domain"] = nsErr.domain
                    meta["error_code"] = "\(nsErr.code)"
                    meta["error_detail"] = desc
                    recorder?.recordUIEvent(
                        type: .webHealth, entityType: "adblock", entityId: "adblock_compile_failed", meta: meta
                    )
                    recorder?.recordRecentError(
                        source: "adblock", code: "\(nsErr.domain):\(nsErr.code)",
                        message: "Failed to compile AdBlock rule list \(identifier): \(desc)"
                    )
                } else if compiled.list == nil {
                    logger.error("AdBlock rule list compile returned nil without error (rule_id=\(identifier, privacy: .public))")
                    var meta = lookupErrMeta
                    meta["event"] = "adblock_compile_nil"
                    meta["rule_id"] = identifier
                    recorder?.recordUIEvent(
                        type: .webHealth, entityType: "adblock", entityId: "adblock_compile_nil", meta: meta
                    )
                }
                resolved = compiled.list
            }
            if let resolved { cachedRuleList = resolved }
            return resolved
        }
        inFlightTask = task
        defer { inFlightTask = nil }
        return await task.value
    }
}
