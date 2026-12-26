import Foundation
import WebKit

@MainActor
public final class GeistFontURLSchemeHandler: NSObject, WKURLSchemeHandler {
    public enum CORSResolution: Equatable, Sendable {
        case allow(origin: String)
        case deny
    }

    public struct AssetResponse {
        public let response: HTTPURLResponse
        public let data: Data
    }

    nonisolated public static let scheme = "ielts-wb-asset"
    nonisolated public static let fontHost = "fonts"
    nonisolated public static let fontPath = "/geist-wght.ttf"
    nonisolated public static let fontURLString = "ielts-wb-asset://fonts/geist-wght.ttf"
    nonisolated public static let fontURL = URL(string: "ielts-wb-asset://fonts/geist-wght.ttf")!
    nonisolated public static let contentType = "font/ttf"
    nonisolated public static let cacheControl = "public, max-age=31536000, immutable"
    nonisolated public static let fallbackMessageHandlerName = "ieltsWorkbenchGeistFontFallback"

    private var cachedFontData: Data?
    private let fontDataLoader: () -> Data?

    public init(initialData: Data? = nil, fontDataLoader: (() -> Data?)? = nil) {
        if let initialData, !initialData.isEmpty {
            self.cachedFontData = initialData
        }
        self.fontDataLoader = fontDataLoader ?? Self.loadGeistVariableFontDataFromDisk
        super.init()
    }

    public var isFontDataCached: Bool {
        cachedFontData != nil
    }

    public func configureFontData(_ data: Data?) {
        guard let data, !data.isEmpty else { return }
        cachedFontData = data
    }

    public func clearCachedFontData() {
        cachedFontData = nil
    }

    public func resolveFontData() -> Data? {
        if let cached = cachedFontData, !cached.isEmpty {
            return cached
        }
        guard let loaded = fontDataLoader(), !loaded.isEmpty else {
            return nil
        }
        cachedFontData = loaded
        return loaded
    }

    nonisolated public static func isFontAssetURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == fontHost,
              url.path == fontPath,
              url.query == nil,
              url.fragment == nil,
              url.port == nil,
              url.user == nil,
              !url.absoluteString.contains("..")
        else { return false }
        return true
    }

    nonisolated public static func resolveCORSOrigin(for request: URLRequest) -> CORSResolution {
        if let rawOrigin = headerValue(named: "origin", in: request), !rawOrigin.isEmpty {
            guard let normalized = normalizedAllowedOrigin(from: rawOrigin) else {
                return .deny
            }
            return .allow(origin: normalized)
        }
        if let rawReferer = headerValue(named: "referer", in: request),
           let normalized = normalizedAllowedOrigin(from: rawReferer) {
            return .allow(origin: normalized)
        }
        return .allow(origin: "*")
    }

    public func buildResponse(for request: URLRequest) -> Result<AssetResponse, URLError> {
        guard let url = request.url, Self.isFontAssetURL(url) else {
            return .failure(URLError(.fileDoesNotExist))
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET" || method == "HEAD" || method == "OPTIONS" else {
            return .failure(URLError(.unsupportedURL))
        }
        guard case .allow(let allowOrigin) = Self.resolveCORSOrigin(for: request) else {
            return .failure(URLError(.noPermissionsToReadFile))
        }

        if method == "OPTIONS" {
            let headers: [String: String] = [
                "Cache-Control": Self.cacheControl,
                "Content-Length": "0",
                "Access-Control-Allow-Origin": allowOrigin,
                "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
                "Vary": "Origin",
            ]
            guard let httpResponse = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) else {
                return .failure(URLError(.cannotDecodeRawData))
            }
            return .success(AssetResponse(response: httpResponse, data: Data()))
        }

        guard let fontData = resolveFontData(), !fontData.isEmpty else {
            return .failure(URLError(.fileDoesNotExist))
        }

        let headers: [String: String] = [
            "Content-Type": Self.contentType,
            "Cache-Control": Self.cacheControl,
            "Content-Length": "\(fontData.count)",
            "Access-Control-Allow-Origin": allowOrigin,
            "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
            "Vary": "Origin",
        ]
        guard let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            return .failure(URLError(.cannotDecodeRawData))
        }
        let body = method == "HEAD" ? Data() : fontData
        return .success(AssetResponse(response: httpResponse, data: body))
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        switch buildResponse(for: urlSchemeTask.request) {
        case .success(let asset):
            urlSchemeTask.didReceive(asset.response)
            if !asset.data.isEmpty {
                urlSchemeTask.didReceive(asset.data)
            }
            urlSchemeTask.didFinish()
        case .failure(let error):
            urlSchemeTask.didFailWithError(error)
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // Responses are delivered synchronously before `start` returns, so no deferred work remains.
    }

    nonisolated public static let fontFaceUserScriptSource: String = """
    (() => { "use strict";
      const h = String((window.location && window.location.hostname) || "").toLowerCase();
      if ((h !== "ielts.koolearn.com" && h !== "liuxue.koolearn.com") || window.__ieltsWbGeistFontInstalled) return;
      window.__ieltsWbGeistFontInstalled = true;
      const fontURL = "\(fontURLString)";
      const handlerName = "\(fallbackMessageHandlerName)";
      let fallbackRequested = false;
      let fallbackApplied = false;
      const cleanup = () => {
        document.removeEventListener("securitypolicyviolation", onCSP);
        if (fallbackApplied || !fallbackRequested) {
          try { delete window.__ieltsWbApplyGeistFontFallback; } catch (_) { window.__ieltsWbApplyGeistFontFallback = undefined; }
        }
      };
      window.__ieltsWbApplyGeistFontFallback = (b64) => {
        if (fallbackApplied || typeof b64 !== "string" || !b64.length) return;
        if (typeof FontFace !== "function" || !document.fonts || typeof document.fonts.add !== "function") {
          fallbackApplied = true;
          cleanup();
          return;
        }
        fallbackApplied = true;
        cleanup();
        try {
          const bin = atob(b64);
          const bytes = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i += 1) bytes[i] = bin.charCodeAt(i);
          new FontFace("Geist", bytes.buffer, { weight: "400 700", style: "normal", display: "swap" })
            .load()
            .then((f) => document.fonts.add(f))
            .catch(() => {});
        } catch (_) {}
      };
      const requestFallback = (reason) => {
        if (fallbackRequested || fallbackApplied) return;
        fallbackRequested = true;
        document.removeEventListener("securitypolicyviolation", onCSP);
        try {
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[handlerName];
          if (handler && typeof handler.postMessage === "function") {
            handler.postMessage({ reason: String(reason || "unknown") });
          }
        } catch (_) {}
      };
      function onCSP(ev) {
        const directive = String((ev && (ev.effectiveDirective || ev.violatedDirective)) || "").toLowerCase();
        const blocked = String((ev && ev.blockedURI) || "").toLowerCase();
        if (directive.indexOf("font-src") !== -1 || blocked.indexOf("\(scheme):") === 0) {
          requestFallback("csp_font_src");
        }
      }
      document.addEventListener("securitypolicyviolation", onCSP);
      const inject = () => {
        const root = document.documentElement;
        if (!root) return false;
        if (!document.getElementById("ielts-wb-geist-font")) {
          const s = document.createElement("style");
          s.id = "ielts-wb-geist-font";
          s.type = "text/css";
          s.textContent = '@font-face { font-family: "Geist"; src: url("' + fontURL + '") format("truetype"); font-weight: 400 700; font-style: normal; font-display: swap; }';
          (document.head || root).appendChild(s);
        }
        if (!document.fonts || typeof document.fonts.load !== "function") {
          cleanup();
        } else {
          document.fonts.load('400 14px "Geist"')
            .then((fs) => {
              const loaded = Array.isArray(fs) && fs.length > 0 && fs.some((f) => !f || f.status === "loaded" || f.status === undefined);
              if (!loaded) requestFallback("fonts_load_empty");
              else cleanup();
            })
            .catch(() => requestFallback("fonts_load_rejected"));
        }
        return true;
      };
      if (!inject()) document.addEventListener("DOMContentLoaded", inject, { once: true });
    })();
    """

    public static func makeFontFaceUserScript() -> WKUserScript {
        WKUserScript(source: fontFaceUserScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    nonisolated public static func makeFallbackDeliveryScript(base64: String) -> String {
        "window.__ieltsWbApplyGeistFontFallback && window.__ieltsWbApplyGeistFontFallback(\"\(base64)\");"
    }

    nonisolated public static func loadGeistVariableFontDataFromDisk() -> Data? {
        let viewsBundleName = "IELTSWorkbench_IELTSViews.bundle"
        let bundles = [
            Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent(viewsBundleName)) },
            Bundle(url: Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent(viewsBundleName)),
            Bundle.main,
        ].compactMap { $0 } + Bundle.allBundles
        for bundle in bundles {
            for subdir in ["Fonts", "Resources/Fonts", nil] as [String?] {
                if let url = bundle.url(forResource: "Geist[wght]", withExtension: "ttf", subdirectory: subdir),
                   let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }

    nonisolated private static func headerValue(named name: String, in request: URLRequest) -> String? {
        guard let headers = request.allHTTPHeaderFields else { return nil }
        for (key, value) in headers where key.caseInsensitiveCompare(name) == .orderedSame {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    nonisolated private static func normalizedAllowedOrigin(from raw: String) -> String? {
        guard let parsed = URL(string: raw),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty,
              KoolearnWebController.isAllowedPracticeHost(host)
        else { return nil }
        return "https://\(host)"
    }
}
