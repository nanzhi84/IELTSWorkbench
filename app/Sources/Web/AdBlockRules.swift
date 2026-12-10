import Foundation
import WebKit

/// Validated WebKit Content Blocker rule set for Koolearn Practice Studio.
/// Avoids regex disjunctions (`|`), which WebKit `WKContentRuleListStore` rejects.
internal enum AdBlockRules {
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
    static func loadOrCompileRuleList() async -> WKContentRuleList? {
        if let cachedRuleList { return cachedRuleList }
        if let inFlightTask { return await inFlightTask.value }
        guard let store = WKContentRuleListStore.default() else { return nil }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            let stored = await withCheckedContinuation { cont in
                store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in cont.resume(returning: list) }
            }
            let resolved: WKContentRuleList?
            if let stored {
                resolved = stored
            } else {
                resolved = await withCheckedContinuation { cont in
                    store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON) { list, _ in
                        cont.resume(returning: list)
                    }
                }
            }
            if let resolved { cachedRuleList = resolved }
            return resolved
        }
        inFlightTask = task
        defer { inFlightTask = nil }
        return await task.value
    }
}
