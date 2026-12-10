import AppKit
import CoreText
import Foundation
import SwiftUI

public enum GeistFontRegistry {
    public static let regularPostScriptName = "Geist-Regular"
    public static let mediumPostScriptName = "Geist-Medium"
    public static let semiBoldPostScriptName = "Geist-SemiBold"
    public static let boldPostScriptName = "Geist-Bold"

    private static let cjkCascade: [String: String] = [
        regularPostScriptName: "PingFangSC-Regular",
        mediumPostScriptName: "PingFangSC-Medium",
        semiBoldPostScriptName: "PingFangSC-Semibold",
        boldPostScriptName: "PingFangSC-Semibold",
    ]
    private static let maxCachedFonts = 64
    private static let lock = NSLock()
    private static var nsFontCache: [NSFontCacheKey: NSFont] = [:]

    private struct NSFontCacheKey: Hashable {
        let postScriptName: String
        let sizeTenths: Int
        let tabular: Bool
    }

    private static let registerMemoryPurgeOnce: Void = {
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler { lock.withLock { nsFontCache.removeAll(keepingCapacity: false) } }
    }()

    private static let registerStaticFontsOnce: Void = {
        let names = [regularPostScriptName, mediumPostScriptName, semiBoldPostScriptName, boldPostScriptName]
        let urls = names.compactMap { fontResourceURL(fileName: "\($0).ttf") as CFURL? }
        if !urls.isEmpty { CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil) }
    }()

    public static func registerIfNeeded() { _ = registerStaticFontsOnce }
    public static let variableFontBase64: String? = fontResourceURL(fileName: "Geist[wght].ttf")
        .flatMap { try? Data(contentsOf: $0).base64EncodedString() }

    public static func swiftUIFont(postScriptName: String, size: CGFloat, tabular: Bool = false) -> Font {
        registerIfNeeded()
        let base = Font.custom(postScriptName, fixedSize: size)
        return tabular ? base.monospacedDigit() : base
    }

    public static func nsFont(
        postScriptName: String, size: CGFloat, fallbackWeight: NSFont.Weight = .regular, tabular: Bool = false
    ) -> NSFont {
        registerIfNeeded()
        let key = NSFontCacheKey(postScriptName: postScriptName, sizeTenths: Int((size * 10).rounded()), tabular: tabular)
        if let cached = lock.withLock({ nsFontCache[key] }) { return cached }

        let base = NSFont(name: postScriptName, size: size) ?? NSFont.systemFont(ofSize: size, weight: fallbackWeight)
        var attrs: [NSFontDescriptor.AttributeName: Any] = [:]
        if let cjk = cjkCascade[postScriptName] { attrs[.cascadeList] = [NSFontDescriptor(name: cjk, size: size)] }
        if tabular {
            attrs[.featureSettings] = [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
            ]]
        }
        let finalFont = attrs.isEmpty ? base : (NSFont(descriptor: base.fontDescriptor.addingAttributes(attrs), size: size) ?? base)
        _ = registerMemoryPurgeOnce
        lock.withLock {
            if nsFontCache.count >= maxCachedFonts { nsFontCache.removeAll(keepingCapacity: true) }
            nsFontCache[key] = finalFont
        }
        return finalFont
    }

    private static func fontResourceURL(fileName: String) -> URL? {
        let nsName = fileName as NSString
        return (["Fonts", "Resources/Fonts", nil] as [String?]).lazy.compactMap {
            Bundle.module.url(forResource: nsName.deletingPathExtension, withExtension: nsName.pathExtension, subdirectory: $0)
        }.first
    }
}
