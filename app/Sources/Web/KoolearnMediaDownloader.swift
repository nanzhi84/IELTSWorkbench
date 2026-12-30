import AVFoundation
import CryptoKit
import Foundation
import IELTSData
import os
import WebKit

public enum KoolearnMediaDownloader {
    private static let requestTimeoutSeconds: TimeInterval = 30
    private static let resourceTimeoutSeconds: TimeInterval = 180
    private static let maxConcurrency: Int = 2
    private static let maxDurationProbeConcurrency: Int = 4
    private static let transientRetryDelays: [Duration] = [.milliseconds(350), .milliseconds(900)]
    private static let transientRetryDelay: Duration = .milliseconds(450)
    private static let allowedHostSuffixes = [
        "koocdn.com", "koolearn.com", "xdf.cn",
    ]
    private static let allowedCloudStorageHosts: Set<String> = []
    private static let logger = ObsLog.logger(category: "KoolearnMediaDownloader")
    private static let singleFlight = SingleFlightMediaCoordinator()
    private static let observabilityBox = WeakObservabilityBox()
    private static let downloadGate = MediaDownloadGate(observabilityBox: observabilityBox)
    private static let sharedSessionManager = SharedMediaSessionManager()
    private static let resolvedURLCache = ResolvedMediaURLCache()

    private final class WeakObservabilityBox: Sendable {
        private struct State: Sendable {
            weak var recorder: ObservabilityRecorder?
        }
        private let state = OSAllocatedUnfairLock<State>(initialState: State())
        func setRecorder(_ recorder: ObservabilityRecorder?) { state.withLock { $0.recorder = recorder } }
        func currentRecorder() -> ObservabilityRecorder? { state.withLock { $0.recorder } }
        func emitGateEvent(entityId: String, meta: [String: String], errorMessage: String) {
            let recorder = state.withLock { $0.recorder }
            recorder?.recordUIEvent(type: .mediaGate, entityType: "media_gate", entityId: entityId, meta: meta)
            recorder?.recordRecentError(source: "media_gate", code: entityId, message: errorMessage)
        }
    }

    public static func configureObservabilityRecorder(_ recorder: ObservabilityRecorder?) { observabilityBox.setRecorder(recorder) }
    static func clearResolvedURLCache() { resolvedURLCache.clear() }

    public struct MediaCacheFailureDetail: Codable, Equatable, Hashable, Sendable {
        public let kind, host, path, errorCode: String
        public let httpStatus: Int?
        public let retries: Int
        public let detail: String?

        enum CodingKeys: String, CodingKey {
            case kind, host, path, retries, detail
            case errorCode = "error_code", httpStatus = "http_status"
        }

        public init(
            kind: String, host: String, path: String = "", errorCode: String,
            httpStatus: Int? = nil, retries: Int = 0, detail: String? = nil
        ) {
            self.kind = kind; self.host = host; self.path = path; self.errorCode = errorCode
            self.httpStatus = httpStatus; self.retries = max(0, retries); self.detail = detail
        }
    }

    public struct MediaCacheOutcome: Sendable {
        public let draft: CaptureDraft
        public let cachedCount, cacheHitCount, downloadedCount, failedCount, rejectedHostCount: Int
        public let diagnosticMessage: String?
        public let durationMs: Double
        public let failures: [MediaCacheFailureDetail]

        public init(
            draft: CaptureDraft, cachedCount: Int, failedCount: Int,
            diagnosticMessage: String?, durationMs: Double = 0, rejectedHostCount: Int = 0,
            cacheHitCount: Int? = nil, downloadedCount: Int? = nil,
            failures: [MediaCacheFailureDetail] = []
        ) {
            self.draft = draft
            let safeCached = max(0, cachedCount)
            let (hit, dl): (Int, Int) = switch (cacheHitCount, downloadedCount) {
            case let (h?, d?): (max(0, h), max(0, d))
            case let (h?, nil): (max(0, min(h, safeCached)), max(0, safeCached - max(0, min(h, safeCached))))
            case let (nil, d?): (max(0, safeCached - max(0, min(d, safeCached))), max(0, min(d, safeCached)))
            case (nil, nil): (0, safeCached)
            }
            self.cacheHitCount = hit; self.downloadedCount = dl; self.cachedCount = hit + dl
            self.failedCount = max(0, failedCount); self.diagnosticMessage = diagnosticMessage
            self.durationMs = max(0, durationMs.isFinite ? durationMs : 0)
            self.rejectedHostCount = max(0, rejectedHostCount); self.failures = failures
        }

        public func failuresJSON(maxItems: Int = 20) -> String? {
            failures.isEmpty ? nil : ObsCompactJSON.encode(Array(failures.prefix(max(1, maxItems))))
        }

        public func summaryMeta(maxFailures: Int = 10) -> [String: String] {
            var meta: [String: String] = [
                "media_cached_count": "\(cachedCount)", "media_cache_hit_count": "\(cacheHitCount)",
                "media_downloaded_count": "\(downloadedCount)", "media_failed_count": "\(failedCount)",
                "media_rejected_host_count": "\(rejectedHostCount)", "media_duration_ms": String(format: "%.2f", durationMs),
            ]
            if let encoded = failuresJSON(maxItems: maxFailures) { meta["media_failures"] = encoded }
            return meta
        }
    }

    private struct MediaResolveResult: Sendable { let path: String; let fromCache: Bool }
    private struct DownloadFailure: Error, Sendable { let error: DownloadError; let retries: Int }

    private static func sanitizedHostAndPath(fromCleanURL cleanURL: String, fallbackHost: String, fallbackPath: String? = nil) -> (host: String, path: String) {
        if let comps = URLComponents(string: cleanURL) {
            let rawHost = (comps.host ?? "").webLowerTrimmed
            return (rawHost.isEmpty ? fallbackHost : ObsSanitizer.sanitizeText(rawHost, maxLength: 128), ObsSanitizer.sanitizeText(comps.path, maxLength: 160))
        }
        return (fallbackHost, ObsSanitizer.sanitizeText(fallbackPath ?? cleanURL, maxLength: 80))
    }

    private static func sanitizedHostAndPath(from url: URL) -> (host: String, path: String) {
        let hp = sanitizedHostAndPath(fromCleanURL: ObsSanitizer.sanitizeURL(url.absoluteString), fallbackHost: url.host(percentEncoded: false)?.webLowerTrimmed ?? "unknown", fallbackPath: url.path(percentEncoded: false))
        return (hp.host.isEmpty ? "unknown" : hp.host, hp.path)
    }

    private static func sanitizedHostAndPath(from raw: String, sourceUrl: String) -> (host: String, path: String) {
        let trimmed = raw.webTrimmed
        guard !trimmed.isEmpty else { return ("empty", "") }
        let candidate = WebSharedJSON.resolveCandidateURLString(trimmed, sourceUrl: sourceUrl) ?? trimmed
        return sanitizedHostAndPath(fromCleanURL: ObsSanitizer.sanitizeURL(candidate), fallbackHost: "invalid_url")
    }

    private static func uniqueSanitizedRejectedHosts(from failures: [MediaCacheFailureDetail], maxCount: Int = 5) -> [String] {
        var seen = Set<String>()
        var hosts: [String] = []
        let limit = max(1, maxCount)
        for item in failures where item.errorCode == "host_not_allowed" {
            let safeHost = ObsSanitizer.sanitizeText(item.host.webLowerTrimmed, maxLength: 128)
            guard !safeHost.isEmpty, seen.insert(safeHost).inserted else { continue }
            hosts.append(safeHost)
            if hosts.count >= limit { break }
        }
        return hosts
    }

    private static func encodeBoundedFailures(_ failures: [MediaCacheFailureDetail], maxItems: Int = 5) -> String? {
        failures.isEmpty ? nil : ObsCompactJSON.encode(Array(failures.prefix(max(1, maxItems))))
    }

    private typealias DownloadContext = (
        referer: String, cookies: [HTTPCookie], store: AttachmentStore,
        cookieProvider: @Sendable () async -> [HTTPCookie]
    )

    public static func isExcludedSpeakingAudioURL(_ raw: String) -> Bool {
        raw.lowercased().contains("/yd/imfile/teacher/")
    }

    public static func isExcludedSpeakingAudioURL(_ url: URL) -> Bool {
        url.path(percentEncoded: false).lowercased().contains("/yd/imfile/teacher/")
            || url.absoluteString.lowercased().contains("/yd/imfile/teacher/")
    }

    public static func isAllowedMediaURL(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && isAllowedHost(url.host(percentEncoded: false)) }

    private static func isAllowedCloudStorageHost(_ host: String) -> Bool {
        allowedCloudStorageHosts.contains(host)
    }

    private static func isAllowedHost(_ rawHost: String?) -> Bool {
        guard var host = rawHost?.webLowerTrimmed, !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        if allowedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        return isAllowedCloudStorageHost(host)
    }

    public static func normalizedDownloadURL(from raw: String, sourceUrl: String = "") -> URL? {
        normalizedHTTPSURL(from: raw, sourceUrl: sourceUrl).flatMap { isAllowedMediaURL($0) ? $0 : nil }
    }

    public static func canonicalMediaLookupKey(for url: URL) -> String {
        AttachmentStore.canonicalRemoteURLKey(url.absoluteString) ?? url.absoluteString
    }

    public static func canonicalMediaLookupKey(from raw: String, sourceUrl: String = "") -> String? {
        normalizedDownloadURL(from: raw, sourceUrl: sourceUrl).map(canonicalMediaLookupKey(for:))
    }

    public static func detectValidatedExtension(
        data: Data, kind: AttachmentKind, contentType: String? = nil, url: URL? = nil
    ) -> String? {
        guard data.count >= 4 else { return nil }
        if let ct = contentType?.webLowerTrimmed, !ct.isEmpty {
            if ct.hasPrefix("text/") || ct.contains("application/json")
                || ct.contains("application/xml") || ct.contains("application/javascript") { return nil }
        }
        var b = (
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        let n = min(data.count, 12)
        _ = withUnsafeMutableBytes(of: &b) { dst in
            data.copyBytes(to: dst.bindMemory(to: UInt8.self), count: n)
        }
        switch kind {
        case .audio:
            if b.0 == 0x49 && b.1 == 0x44 && b.2 == 0x33 { return "mp3" }
            if n >= 12 && b.4 == 0x66 && b.5 == 0x74 && b.6 == 0x79 && b.7 == 0x70 { return "m4a" }
            if n >= 12 && b.0 == 0x52 && b.1 == 0x49 && b.2 == 0x46 && b.3 == 0x46
                && b.8 == 0x57 && b.9 == 0x41 && b.10 == 0x56 && b.11 == 0x45 { return "wav" }
            if b.0 == 0x4F && b.1 == 0x67 && b.2 == 0x67 && b.3 == 0x53 { return "ogg" }
            if b.0 == 0xFF && (b.1 & 0xE0) == 0xE0 {
                return (((b.1 & 0x06) >> 1) == 0 || url?.pathExtension.lowercased() == "aac") ? "aac" : "mp3"
            }
            return nil
        case .image:
            if n >= 8 && b.0 == 0x89 && b.1 == 0x50 && b.2 == 0x4E && b.3 == 0x47
                && b.4 == 0x0D && b.5 == 0x0A && b.6 == 0x1A && b.7 == 0x0A { return "png" }
            if b.0 == 0xFF && b.1 == 0xD8 && b.2 == 0xFF { return "jpg" }
            if n >= 6 && b.0 == 0x47 && b.1 == 0x49 && b.2 == 0x46 && b.3 == 0x38
                && (b.4 == 0x37 || b.4 == 0x39) && b.5 == 0x61 { return "gif" }
            if n >= 12 && b.0 == 0x52 && b.1 == 0x49 && b.2 == 0x46 && b.3 == 0x46
                && b.8 == 0x57 && b.9 == 0x45 && b.10 == 0x42 && b.11 == 0x50 { return "webp" }
            return nil
        }
    }

    private struct PrefetchJob: Sendable {
        let url: URL
        let kind: AttachmentKind
    }

    private struct PrefetchJobOutcome: Sendable {
        let url: URL
        let kind: AttachmentKind
        let error: Error?
    }

    private static func shouldStopProactiveBatch(for error: Error) -> Bool {
        if error is CancellationError { return true }
        let unwrapped = (error as? DownloadFailure)?.error ?? (error as? DownloadError)
        switch unwrapped {
        case .proactivePaused, .proactiveBudgetExhausted, .cancelled:
            return true
        case .httpStatus(let code, _) where code == 429 || code == 401:
            return true
        default:
            return false
        }
    }

    private static func runBoundedWorkerPool<Job: Sendable, Output: Sendable>(
        _ jobs: [Job],
        maxConcurrency: Int = maxConcurrency,
        operation: @escaping @Sendable (Job) async -> Output,
        onResult: (Output) -> Bool
    ) async {
        guard !jobs.isEmpty, !Task.isCancelled else { return }
        let limit = max(1, min(maxConcurrency, jobs.count))
        await withTaskGroup(of: Output.self) { group in
            var nextIdx = 0
            func enqueueNext() {
                let job = jobs[nextIdx]
                nextIdx += 1
                group.addTask {
                    await operation(job)
                }
            }
            while nextIdx < limit { enqueueNext() }
            var shouldStop = false
            while let output = await group.next() {
                if !shouldStop {
                    if !onResult(output) {
                        shouldStop = true
                        group.cancelAll()
                        continue
                    }
                    if nextIdx < jobs.count && !Task.isCancelled {
                        enqueueNext()
                    }
                }
            }
        }
    }

    public static func prefetchMedia(
        urls: [(url: String, kind: AttachmentKind)], sourceUrl: String = "", attachmentStore: AttachmentStore,
        observabilityRecorder: ObservabilityRecorder? = nil
    ) async {
        if let observabilityRecorder { observabilityBox.setRecorder(observabilityRecorder) }
        await prefetchMediaInternal(
            urls: urls,
            sourceUrl: sourceUrl,
            observabilityRecorder: observabilityRecorder,
            cachedPathLookup: { attachmentStore.cachedRelativePath(forRemoteURL: $0) },
            shouldSkipBatch: { await downloadGate.shouldSkipProactiveBatch() },
            makeJobRunner: {
                let cookies = await fetchWebKitCookies()
                guard !Task.isCancelled else { return nil }
                let ctx: DownloadContext = (resolveReferer(from: sourceUrl), cookies, attachmentStore, { await fetchWebKitCookies() })
                return { url, kind in
                    _ = try await resolveOrDownloadSingle(url: url, kind: kind, context: ctx, mode: .proactivePrefetch)
                }
            }
        )
    }

    private static func prefetchMediaInternal(
        urls: [(url: String, kind: AttachmentKind)],
        sourceUrl: String = "",
        maxConcurrency: Int = maxConcurrency,
        observabilityRecorder: ObservabilityRecorder? = nil,
        cachedPathLookup: (String) -> String?,
        shouldSkipBatch: () async -> Bool,
        makeJobRunner: () async -> (@Sendable (URL, AttachmentKind) async throws -> Void)?
    ) async {
        guard !urls.isEmpty, !Task.isCancelled else { return }
        var seen = Set<String>()
        var rejectedCount = 0
        var failedCount = 0
        var failures: [MediaCacheFailureDetail] = []
        var uniqueJobs: [PrefetchJob] = []

        func emitBatchTelemetry() {
            guard rejectedCount > 0 || failedCount > 0 else { return }
            guard let recorder = observabilityRecorder ?? observabilityBox.currentRecorder() else { return }
            let code = failures.first?.errorCode ?? (failedCount > 0 ? "media_download_failed" : "host_not_allowed")
            let message: String
            if failedCount > 0 && rejectedCount > 0 {
                message = "Proactive media prefetch failed for \(failedCount) asset(s) and rejected \(rejectedCount) host(s)"
            } else if failedCount > 0 {
                message = "Proactive media prefetch failed for \(failedCount) asset(s)"
            } else {
                message = "Proactive media prefetch rejected \(rejectedCount) host(s) by allowlist"
            }
            var extra: [String: String] = [
                "mode": "proactive_prefetch",
                "failed_count": "\(failedCount)",
                "rejected_host_count": "\(rejectedCount)",
            ]
            let rejectedHosts = uniqueSanitizedRejectedHosts(from: failures, maxCount: 5)
            if !rejectedHosts.isEmpty { extra["rejected_hosts"] = rejectedHosts.joined(separator: ",") }
            if let encoded = encodeBoundedFailures(failures, maxItems: 5) { extra["media_failures"] = encoded }
            recorder.recordErrorAndRecovery(
                category: .media, source: "KoolearnMediaDownloader",
                code: code, message: message, recovery: .fallback, extra: extra
            )
        }
        defer { emitBatchTelemetry() }

        for entry in urls {
            let trimmed = entry.url.webTrimmed
            guard !trimmed.isEmpty else { continue }
            if entry.kind == .audio && isExcludedSpeakingAudioURL(trimmed) { continue }
            guard let url = normalizedDownloadURL(from: trimmed, sourceUrl: sourceUrl) else {
                rejectedCount += 1
                let hp = sanitizedHostAndPath(from: trimmed, sourceUrl: sourceUrl)
                logger.notice("Proactive prefetch URL rejected by media host allowlist (host=\(hp.host, privacy: .public), path=\(hp.path, privacy: .public))")
                failures.append(MediaCacheFailureDetail(
                    kind: entry.kind.rawValue, host: hp.host, path: hp.path,
                    errorCode: "host_not_allowed", detail: "Rejected by media host allowlist"
                ))
                continue
            }
            if entry.kind == .audio && isExcludedSpeakingAudioURL(url) { continue }
            guard seen.insert("\(entry.kind.rawValue):\(canonicalMediaLookupKey(for: url))").inserted else { continue }
            if cachedPathLookup(url.absoluteString) != nil {
                ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)
                continue
            }
            uniqueJobs.append(PrefetchJob(url: url, kind: entry.kind))
        }
        guard !uniqueJobs.isEmpty, !(await shouldSkipBatch()) else { return }
        guard let performJob = await makeJobRunner(), !Task.isCancelled else { return }
        await runBoundedWorkerPool(
            uniqueJobs,
            maxConcurrency: maxConcurrency,
            operation: { job in
                do {
                    try await performJob(job.url, job.kind)
                    return PrefetchJobOutcome(url: job.url, kind: job.kind, error: nil)
                } catch {
                    return PrefetchJobOutcome(url: job.url, kind: job.kind, error: error)
                }
            },
            onResult: { outcome in
                guard let error = outcome.error else { return true }
                if error is CancellationError { return false }
                let failure = mapDownloadFailure(error)
                let unwrapped = failure.error
                let desc = ObsSanitizer.sanitizeText(unwrapped.localizedDescription, maxLength: 200)
                logger.debug("Proactive clone skipped (\(outcome.kind.rawValue, privacy: .public)): \(desc, privacy: .public)")
                switch unwrapped {
                case .proactivePaused, .proactiveBudgetExhausted, .cancelled:
                    break
                case .hostNotAllowed(let blockedHost):
                    rejectedCount += 1
                    let hp = sanitizedHostAndPath(from: outcome.url)
                    let safeBlockedHost = ObsSanitizer.sanitizeText(blockedHost.webLowerTrimmed, maxLength: 128)
                    let resolvedHost = safeBlockedHost.isEmpty ? hp.host : safeBlockedHost
                    logger.notice("Proactive prefetch redirect rejected by media host allowlist (host=\(resolvedHost, privacy: .public), path=\(hp.path, privacy: .public))")
                    failures.append(MediaCacheFailureDetail(
                        kind: outcome.kind.rawValue, host: resolvedHost, path: hp.path,
                        errorCode: unwrapped.errorCode, httpStatus: unwrapped.httpStatusCode,
                        retries: failure.retries, detail: desc
                    ))
                case .httpStatus(let code, _) where code == 429 || code == 401:
                    failedCount += 1
                    let hp = sanitizedHostAndPath(from: outcome.url)
                    failures.append(MediaCacheFailureDetail(
                        kind: outcome.kind.rawValue, host: hp.host, path: hp.path,
                        errorCode: unwrapped.errorCode, httpStatus: code,
                        retries: failure.retries, detail: desc
                    ))
                default:
                    failedCount += 1
                    let hp = sanitizedHostAndPath(from: outcome.url)
                    failures.append(MediaCacheFailureDetail(
                        kind: outcome.kind.rawValue, host: hp.host, path: hp.path,
                        errorCode: unwrapped.errorCode, httpStatus: unwrapped.httpStatusCode,
                        retries: failure.retries, detail: desc
                    ))
                }
                return !shouldStopProactiveBatch(for: error)
            }
        )
    }

    static func prefetchMediaFromDraft(
        _ draft: CaptureDraft, attachmentStore: AttachmentStore, observabilityRecorder: ObservabilityRecorder? = nil
    ) async {
        var items: [(url: String, kind: AttachmentKind)] = []
        func add(_ raw: String, _ kind: AttachmentKind) { if !raw.webTrimmed.isEmpty { items.append((raw, kind)) } }
        let sourceUrl: String
        switch draft {
        case .objectiveTest(let obj):
            sourceUrl = obj.sourceUrl
            for mat in obj.materials {
                if obj.skill == .listening { add(mat.audioUrl, .audio) }
                mat.questionGroups.forEach { ($0.imageUrls ?? []).forEach { add($0, .image) } }
            }
        case .writing(let w):
            sourceUrl = w.sourceUrl
            ([w.imageUrl] + w.extraImageUrls).forEach { add($0, .image) }
        case .speaking(let s):
            sourceUrl = s.sourceUrl
            s.questions.forEach {
                add($0.questionAudioUrl, .audio)
                add($0.userAudioUrl, .audio)
            }
        case .snapshot: return
        }
        await prefetchMedia(
            urls: items, sourceUrl: sourceUrl, attachmentStore: attachmentStore, observabilityRecorder: observabilityRecorder
        )
    }

    private typealias SpeakingDraftQ = CapturedSpeakingQuestionDraft

    private enum SpeakingAudioSlot: CaseIterable, Sendable {
        case prompt, user
        var role: String { self == .user ? "user" : "prompt" }
        var url: KeyPath<SpeakingDraftQ, String> { self == .user ? \.userAudioUrl : \.questionAudioUrl }
        var local: WritableKeyPath<SpeakingDraftQ, String> { self == .user ? \.userAudioLocalPath : \.questionAudioLocalPath }
        var duration: WritableKeyPath<SpeakingDraftQ, Double?> { self == .user ? \.userAudioDurationSec : \.questionAudioDurationSec }
    }

    private static func isHTTPURLString(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.hasPrefix("http://") || l.hasPrefix("https://")
    }

    private static func isExistingLocalPath(_ path: String, in store: AttachmentStore) -> Bool {
        guard !path.isEmpty else { return false }
        return store.existingFileURL(forRelativePath: path) != nil
    }

    public static func cacheMediaIfNeeded(
        for draft: CaptureDraft, attachmentStore: AttachmentStore,
        observabilityRecorder: ObservabilityRecorder? = nil,
        trace: ObsTraceContext? = nil,
        runId: String? = nil
    ) async -> MediaCacheOutcome {
        await cacheMediaIfNeededInternal(
            for: draft,
            attachmentStore: attachmentStore,
            observabilityRecorder: observabilityRecorder,
            trace: trace,
            runId: runId
        )
    }

    private struct SpeakingDurationTarget: Sendable {
        let idx: Int
        let slot: SpeakingAudioSlot
        let path: String
    }

    private struct DurationProbeOutcome: Sendable {
        let path: String
        let duration: Double?
    }

    private static func probeAudioDurations(
        for paths: [String],
        maxConcurrency: Int = maxDurationProbeConcurrency,
        probe: @escaping @Sendable (String) async -> Double?
    ) async -> [String: Double] {
        var seen = Set<String>()
        let uniquePaths = paths.compactMap { raw -> String? in
            let trimmed = raw.webTrimmed
            return (!trimmed.isEmpty && seen.insert(trimmed).inserted) ? trimmed : nil
        }
        guard !uniquePaths.isEmpty else { return [:] }
        var durationsByPath: [String: Double] = [:]
        durationsByPath.reserveCapacity(uniquePaths.count)
        await runBoundedWorkerPool(
            uniquePaths,
            maxConcurrency: maxConcurrency,
            operation: { path in
                DurationProbeOutcome(path: path, duration: await probe(path))
            },
            onResult: { outcome in
                if let duration = outcome.duration {
                    durationsByPath[outcome.path] = duration
                }
                return true
            }
        )
        return durationsByPath
    }

    private static func cacheMediaIfNeededInternal(
        for draft: CaptureDraft, attachmentStore: AttachmentStore,
        observabilityRecorder: ObservabilityRecorder? = nil,
        trace: ObsTraceContext? = nil,
        runId: String? = nil,
        durationProbeConcurrency: Int = maxDurationProbeConcurrency,
        durationProber: (@Sendable (String, AttachmentStore) async -> Double?)? = nil
    ) async -> MediaCacheOutcome {
        if let observabilityRecorder { observabilityBox.setRecorder(observabilityRecorder) }
        let resolveDuration: @Sendable (String) async -> Double? = { path in
            if let durationProber {
                return await durationProber(path, attachmentStore)
            }
            return await probeLocalAudioDurationSeconds(
                relativePath: path, attachmentStore: attachmentStore,
                observabilityRecorder: observabilityRecorder, trace: trace
            )
        }
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        struct Tally { var hits = 0, downloaded = 0, failed = 0, rejected = 0; var failures: [MediaCacheFailureDetail] = [] }
        var tally = Tally()

        func makeOutcome(_ d: CaptureDraft, diag: String? = nil) -> MediaCacheOutcome {
            let durationMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            let outcome = MediaCacheOutcome(
                draft: d, cachedCount: tally.hits + tally.downloaded, failedCount: tally.failed, diagnosticMessage: diag,
                durationMs: durationMs, rejectedHostCount: tally.rejected, cacheHitCount: tally.hits,
                downloadedCount: tally.downloaded, failures: tally.failures
            )
            let totalOps = tally.hits + tally.downloaded + tally.failed + tally.rejected
            if totalOps > 0, let recorder = observabilityRecorder ?? observabilityBox.currentRecorder() {
                let pageKind = KoolearnCaptureParser.canonicalPageKind(for: d)
                recorder.recordCaptureStage(
                    stage: .mediaDownload, durationMs: outcome.durationMs, runId: runId, pageKind: pageKind,
                    trace: trace, extra: outcome.summaryMeta(maxFailures: 5)
                )
                let cacheMisses = tally.downloaded + tally.failed
                if tally.hits + cacheMisses > 0 {
                    recorder.recordCacheHitRate(
                        cacheName: "media_cache", hits: Int64(tally.hits), misses: Int64(cacheMisses)
                    )
                }
                if tally.failed > 0 || tally.rejected > 0 {
                    let defaultCode = tally.failed == 0 ? "host_not_allowed" : "media_download_failed"
                    let defaultMessage = tally.failed == 0
                        ? "Media cache rejected \(tally.rejected) host(s) by allowlist"
                        : "Media cache failed for \(tally.failed) asset(s)"
                    var extra: [String: String] = [
                        "failed_count": "\(tally.failed)",
                        "rejected_host_count": "\(tally.rejected)",
                        "cached_count": "\(outcome.cachedCount)",
                        "page_kind": pageKind,
                    ]
                    let rejectedHosts = uniqueSanitizedRejectedHosts(from: outcome.failures, maxCount: 5)
                    if !rejectedHosts.isEmpty { extra["rejected_hosts"] = rejectedHosts.joined(separator: ",") }
                    if let encodedFailures = outcome.failuresJSON(maxItems: 5) { extra["media_failures"] = encodedFailures }
                    recorder.recordErrorAndRecovery(
                        category: .media, source: "KoolearnMediaDownloader",
                        code: outcome.failures.first?.errorCode ?? defaultCode,
                        message: diag ?? defaultMessage,
                        recovery: .fallback, trace: trace,
                        extra: extra
                    )
                }
            }
            return outcome
        }

        func recordRejectedHost(rawURL: String, sourceUrl: String, kind: AttachmentKind, rejectNotice: String, tally: inout Tally) {
            tally.rejected += 1
            let hp = sanitizedHostAndPath(from: rawURL, sourceUrl: sourceUrl)
            logger.notice("\(rejectNotice, privacy: .public) (host=\(hp.host, privacy: .public), path=\(hp.path, privacy: .public))")
            tally.failures.append(MediaCacheFailureDetail(
                kind: kind.rawValue, host: hp.host, path: hp.path, errorCode: "host_not_allowed", detail: "Rejected by media host allowlist"
            ))
        }

        @discardableResult
        func enqueueSlot<Tag>(
            existing: String, remote: String, sourceUrl: String, kind: AttachmentKind, tag: Tag,
            rejectNotice: String, jobs: inout [BatchJob<Tag>], tally: inout Tally,
            onCacheHit: (String) -> Void
        ) -> String? {
            let local = existing.webTrimmed
            if isExistingLocalPath(local, in: attachmentStore) { return local }
            let trimmedRemote = remote.webTrimmed
            guard !trimmedRemote.isEmpty else { return nil }
            if kind == .audio && isExcludedSpeakingAudioURL(trimmedRemote) { return nil }
            guard let url = normalizedDownloadURL(from: trimmedRemote, sourceUrl: sourceUrl) else {
                recordRejectedHost(rawURL: trimmedRemote, sourceUrl: sourceUrl, kind: kind, rejectNotice: rejectNotice, tally: &tally)
                return nil
            }
            if kind == .audio && isExcludedSpeakingAudioURL(url) { return nil }
            if let cached = attachmentStore.cachedRelativePath(forRemoteURL: url.absoluteString) {
                ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)
                onCacheHit(cached); tally.hits += 1; return cached
            }
            jobs.append((tag, url, kind))
            return nil
        }

        func runAndTallyBatch<Tag: Sendable>(
            _ jobs: [BatchJob<Tag>], sourceUrl: String, tally: inout Tally,
            onSuccess: (Tag, String) -> Void, onFailure: (Tag, DownloadError) -> String
        ) async {
            guard !jobs.isEmpty else { return }
            var seenKeys = Set<String>()
            let uniqueJobs: [UniqueDownloadJob] = jobs.compactMap { job in
                let key = "\(job.kind.rawValue):\(canonicalMediaLookupKey(for: job.url))"
                return seenKeys.insert(key).inserted ? UniqueDownloadJob(key: key, url: job.url, kind: job.kind) : nil
            }
            let results = await downloadUnique(uniqueJobs, sourceUrl: sourceUrl, attachmentStore: attachmentStore)
            for job in jobs {
                switch results["\(job.kind.rawValue):\(canonicalMediaLookupKey(for: job.url))"] ?? .failure(DownloadFailure(error: .cancelled, retries: 0)) {
                case .success(let resolved):
                    onSuccess(job.tag, resolved.path)
                    if resolved.fromCache { tally.hits += 1 } else { tally.downloaded += 1 }
                case .failure(let failure):
                    tally.failed += 1
                    let err = failure.error, hp = sanitizedHostAndPath(from: job.url)
                    tally.failures.append(MediaCacheFailureDetail(
                        kind: job.kind.rawValue, host: hp.host, path: hp.path, errorCode: err.errorCode,
                        httpStatus: err.httpStatusCode, retries: failure.retries,
                        detail: ObsSanitizer.sanitizeOptionalText(err.errorDescription, maxLength: 200)
                    ))
                    let msg = onFailure(job.tag, err)
                    logger.notice("\(msg, privacy: .public) (host=\(hp.host, privacy: .public), code=\(err.errorCode, privacy: .public), retries=\(failure.retries))")
                }
            }
        }

        switch draft {
        case .objectiveTest(var objective):
            struct GroupKey: Hashable, Sendable { let materialIdx, groupIdx: Int }
            enum ObjJobTag: Sendable { case audio(Int), groupImage(GroupKey, Int) }
            var audioFailures = 0, imageFailures = 0
            var batchJobs: [BatchJob<ObjJobTag>] = []

            if objective.skill == .listening {
                for idx in objective.materials.indices {
                    let part = objective.materials[idx].part
                    enqueueSlot(
                        existing: objective.materials[idx].audioLocalPath, remote: objective.materials[idx].audioUrl,
                        sourceUrl: objective.sourceUrl, kind: .audio, tag: .audio(idx),
                        rejectNotice: "Audio URL rejected by media host allowlist for part \(part)", jobs: &batchJobs, tally: &tally
                    ) { objective.materials[idx].audioLocalPath = $0 }
                }
            }

            var groupStates: [GroupKey: (slots: [String?], fallback: [String])] = [:]
            for matIdx in objective.materials.indices {
                for grpIdx in objective.materials[matIdx].questionGroups.indices {
                    let grp = objective.materials[matIdx].questionGroups[grpIdx]
                    guard let urls = grp.imageUrls, !urls.isEmpty else { continue }
                    let key = GroupKey(materialIdx: matIdx, groupIdx: grpIdx)
                    let rawExisting = grp.imageLocalPaths ?? []
                    var seenExisting = Set<String>()
                    let existingValid = rawExisting.map(\.webTrimmed).filter {
                        isExistingLocalPath($0, in: attachmentStore) && seenExisting.insert($0).inserted
                    }
                    var slots = Array<String?>(repeating: nil, count: urls.count)
                    for (urlIdx, rawImg) in urls.enumerated() {
                        let trimmedImg = rawImg.webTrimmed
                        guard !trimmedImg.isEmpty else { continue }
                        let posCandidate = rawExisting.count == urls.count ? rawExisting[urlIdx].webTrimmed : ""
                        let positionalLocal = isExistingLocalPath(posCandidate, in: attachmentStore) ? posCandidate : nil
                        guard let url = normalizedDownloadURL(from: trimmedImg, sourceUrl: objective.sourceUrl) else {
                            if let positionalLocal { slots[urlIdx] = positionalLocal }
                            else {
                                recordRejectedHost(
                                    rawURL: trimmedImg, sourceUrl: objective.sourceUrl, kind: .image,
                                    rejectNotice: "Question group image URL rejected by media host allowlist", tally: &tally
                                )
                            }
                            continue
                        }
                        if let cached = attachmentStore.cachedRelativePath(forRemoteURL: url.absoluteString) {
                            ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)
                            slots[urlIdx] = cached
                            if !seenExisting.contains(cached) { tally.hits += 1 }
                        } else if let positionalLocal { slots[urlIdx] = positionalLocal }
                        else { batchJobs.append((.groupImage(key, urlIdx), url, .image)) }
                    }
                    groupStates[key] = (slots, existingValid)
                }
            }

            await runAndTallyBatch(batchJobs, sourceUrl: objective.sourceUrl, tally: &tally, onSuccess: { tag, path in
                switch tag {
                case .audio(let idx): objective.materials[idx].audioLocalPath = path
                case .groupImage(let key, let urlIdx):
                    if let n = groupStates[key]?.slots.count, urlIdx < n { groupStates[key]?.slots[urlIdx] = path }
                }
            }, onFailure: { tag, err in
                switch tag {
                case .audio(let idx): audioFailures += 1; return "Audio cache skipped for part \(objective.materials[idx].part): \(err.localizedDescription)"
                case .groupImage: imageFailures += 1; return "Question group image cache skipped: \(err.localizedDescription)"
                }
            })
            for (key, state) in groupStates {
                var seen = Set<String>()
                let paths = (state.slots.compactMap { $0?.webTrimmed } + state.fallback).filter { !$0.isEmpty && seen.insert($0).inserted }
                objective.materials[key.materialIdx].questionGroups[key.groupIdx].imageLocalPaths = paths.isEmpty ? nil : paths
            }
            let diag: String?
            if tally.failed > 0 {
                diag = audioFailures > 0 && imageFailures > 0
                    ? "部分听力音频与配图未能本地缓存（共 \(tally.failed) 份），作答记录已完整保留。"
                    : audioFailures > 0
                        ? "部分听力音频未能本地缓存（\(audioFailures) 份），作答记录已完整保留。"
                        : "部分题目配图未能本地缓存（\(imageFailures) 份），作答记录已完整保留。"
            } else if tally.rejected > 0 {
                let audioRejected = tally.failures.filter { $0.errorCode == "host_not_allowed" && $0.kind == AttachmentKind.audio.rawValue }.count
                let imageRejected = tally.failures.filter { $0.errorCode == "host_not_allowed" && $0.kind == AttachmentKind.image.rawValue }.count
                diag = audioRejected > 0 && imageRejected > 0
                    ? "部分听力音频与配图因域名不在白名单未能本地缓存（共 \(tally.rejected) 份），作答记录已完整保留。"
                    : audioRejected > 0
                        ? "部分听力音频因域名不在白名单未能本地缓存（\(audioRejected) 份），作答记录已完整保留。"
                        : "部分题目配图因域名不在白名单未能本地缓存（\(imageRejected) 份），作答记录已完整保留。"
            } else {
                diag = nil
            }
            return makeOutcome(.objectiveTest(objective), diag: diag)

        case .writing(var writing):
            var jobs: [BatchJob<Int>] = []
            let existingPrimary = writing.imagePath.webTrimmed, rawPrimary = writing.imageUrl.webTrimmed
            let remotePrimary = !rawPrimary.isEmpty ? rawPrimary : (isHTTPURLString(existingPrimary) ? existingPrimary : "")
            enqueueSlot(
                existing: existingPrimary, remote: remotePrimary, sourceUrl: writing.sourceUrl, kind: .image, tag: 0,
                rejectNotice: "Writing primary image URL rejected by media host allowlist", jobs: &jobs, tally: &tally
            ) { writing.imagePath = $0 }
            let missing = writing.extraImageUrls.count - writing.extraImagePaths.count
            if missing > 0 { writing.extraImagePaths.append(contentsOf: Array(repeating: "", count: missing)) }
            for (extraIdx, rawExtra) in writing.extraImageUrls.enumerated() {
                enqueueSlot(
                    existing: writing.extraImagePaths[extraIdx], remote: rawExtra, sourceUrl: writing.sourceUrl,
                    kind: .image, tag: extraIdx + 1,
                    rejectNotice: "Writing extra image URL rejected by media host allowlist", jobs: &jobs, tally: &tally
                ) { writing.extraImagePaths[extraIdx] = $0 }
            }
            await runAndTallyBatch(jobs, sourceUrl: writing.sourceUrl, tally: &tally, onSuccess: { tag, path in
                if tag == 0 { writing.imagePath = path }
                else if tag - 1 < writing.extraImagePaths.count { writing.extraImagePaths[tag - 1] = path }
            }, onFailure: { _, err in "Writing chart cache skipped: \(err.localizedDescription)" })
            let writingDiag: String?
            if tally.failed > 0 {
                writingDiag = "写作图表未能本地缓存（\(tally.failed) 份），作文原文已完整保留。"
            } else if tally.rejected > 0 {
                writingDiag = "写作图表因域名不在白名单未能本地缓存（\(tally.rejected) 份），作文原文已完整保留。"
            } else {
                writingDiag = nil
            }
            return makeOutcome(.writing(writing), diag: writingDiag)

        case .speaking(var speaking):
            var jobs: [BatchJob<(Int, SpeakingAudioSlot)>] = []
            var cachedDurationTargets: [SpeakingDurationTarget] = []
            for idx in speaking.questions.indices {
                for slot in SpeakingAudioSlot.allCases {
                    if let localPath = enqueueSlot(
                        existing: speaking.questions[idx][keyPath: slot.local], remote: speaking.questions[idx][keyPath: slot.url],
                        sourceUrl: speaking.sourceUrl, kind: .audio, tag: (idx, slot),
                        rejectNotice: "Speaking \(slot.role) audio URL rejected by media host allowlist", jobs: &jobs, tally: &tally,
                        onCacheHit: { speaking.questions[idx][keyPath: slot.local] = $0 }
                    ), speaking.questions[idx][keyPath: slot.duration] == nil {
                        let trimmedPath = localPath.webTrimmed
                        if !trimmedPath.isEmpty {
                            cachedDurationTargets.append(SpeakingDurationTarget(idx: idx, slot: slot, path: trimmedPath))
                        }
                    }
                }
            }
            let cachedProbePaths = cachedDurationTargets.map(\.path)
            let probedCachedPathSet = Set(cachedProbePaths)
            async let cachedDurationsTask = probeAudioDurations(
                for: cachedProbePaths,
                maxConcurrency: durationProbeConcurrency,
                probe: resolveDuration
            )
            var downloadedDurationTargets: [SpeakingDurationTarget] = []
            await runAndTallyBatch(jobs, sourceUrl: speaking.sourceUrl, tally: &tally, onSuccess: { tag, path in
                speaking.questions[tag.0][keyPath: tag.1.local] = path
                if speaking.questions[tag.0][keyPath: tag.1.duration] == nil {
                    let trimmedPath = path.webTrimmed
                    if !trimmedPath.isEmpty {
                        downloadedDurationTargets.append(SpeakingDurationTarget(idx: tag.0, slot: tag.1, path: trimmedPath))
                    }
                }
            }, onFailure: { tag, err in "Speaking \(tag.1.role) audio skipped: \(err.localizedDescription)" })
            var durationsByPath = await cachedDurationsTask
            let remainingDownloadPaths = downloadedDurationTargets.map(\.path).filter { !probedCachedPathSet.contains($0) }
            if !remainingDownloadPaths.isEmpty {
                let downloadedDurations = await probeAudioDurations(
                    for: remainingDownloadPaths,
                    maxConcurrency: durationProbeConcurrency,
                    probe: resolveDuration
                )
                for (path, duration) in downloadedDurations {
                    durationsByPath[path] = duration
                }
            }
            for target in cachedDurationTargets + downloadedDurationTargets {
                if speaking.questions[target.idx][keyPath: target.slot.duration] == nil,
                   let duration = durationsByPath[target.path] {
                    speaking.questions[target.idx][keyPath: target.slot.duration] = duration
                }
            }
            let speakingDiag: String?
            if tally.failed > 0 {
                speakingDiag = "部分口语音频未能本地缓存（\(tally.failed) 份），作答记录已完整保留。"
            } else if tally.rejected > 0 {
                speakingDiag = "部分口语音频因域名不在白名单未能本地缓存（\(tally.rejected) 份），作答记录已完整保留。"
            } else {
                speakingDiag = nil
            }
            return makeOutcome(.speaking(speaking), diag: speakingDiag)

        case .snapshot:
            return makeOutcome(draft)
        }
    }

    private static func probeLocalAudioDurationSeconds(
        relativePath: String,
        attachmentStore: AttachmentStore,
        observabilityRecorder: ObservabilityRecorder? = nil,
        trace: ObsTraceContext? = nil
    ) async -> Double? {
        let trimmed = relativePath.webTrimmed
        guard !trimmed.isEmpty, let fileURL = attachmentStore.existingFileURL(forRelativePath: trimmed) else { return nil }
        do {
            let cmDuration = try await AVURLAsset(url: fileURL).load(.duration)
            let sec = CMTimeGetSeconds(cmDuration)
            return (sec.isFinite && sec > 0 && sec < 86_400) ? ((sec * 100).rounded() / 100) : nil
        } catch {
            let safePath = ObsSanitizer.sanitizeText(trimmed, maxLength: 160)
            let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
            logger.warning("Audio duration probe failed for \(safePath, privacy: .public): \(desc, privacy: .public)")
            let recorder = observabilityRecorder ?? observabilityBox.currentRecorder()
            recorder?.recordErrorAndRecovery(
                category: .media,
                source: "KoolearnMediaDownloader",
                code: "audio_duration_probe_failed",
                message: "Audio duration probe failed: \(desc)",
                recovery: .fallback,
                trace: trace,
                extra: [
                    "path": safePath,
                    "file_ext": ObsSanitizer.sanitizeText(fileURL.pathExtension.lowercased(), maxLength: 16),
                ]
            )
            return nil
        }
    }

    private enum DownloadMode: Hashable, Sendable { case proactivePrefetch, userSave }

    private final class CancellableWaiter<Output: Sendable>: Sendable {
        private struct State: Sendable {
            var cancelled = false
            var resumed = false
            var continuation: CheckedContinuation<Output, Error>?
        }
        let id = UUID()
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        func attach(_ continuation: CheckedContinuation<Output, Error>) -> Bool {
            state.withLock { state in
                if state.cancelled { state.resumed = true; return false }
                state.continuation = continuation; return true
            }
        }
        func markCancelled() -> Bool { state.withLock { $0.cancelled = true; return !$0.resumed } }
        func claim(onlyIfActive: Bool = false) -> CheckedContinuation<Output, Error>? {
            state.withLock { state in
                guard !state.resumed, (!onlyIfActive || !state.cancelled) else { return nil }
                state.resumed = true; defer { state.continuation = nil }; return state.continuation
            }
        }
        func finish(with result: Result<Output, Error>) { claim()?.resume(with: result) }
    }

    private struct FlightFailure: Error, Sendable { let underlying: DownloadError; let retries: Int; let executedMode: DownloadMode }

    private static func mapDownloadFailure(_ error: Error) -> DownloadFailure {
        if let df = error as? DownloadFailure { return df }
        if error is CancellationError { return DownloadFailure(error: .cancelled, retries: 0) }
        if let err = error as? DownloadError { return DownloadFailure(error: err, retries: 0) }
        return DownloadFailure(error: .network(error.localizedDescription), retries: 0)
    }

    private actor SingleFlightMediaCoordinator {
        private final class Flight {
            let id = UUID()
            let ticketId = UUID()
            var mode: DownloadMode
            let onPromote: (@Sendable (UUID) -> Void)?
            var waiters: [UUID: CancellableWaiter<MediaResolveResult>] = [:]
            var task: Task<Void, Never>?

            init(mode: DownloadMode, onPromote: (@Sendable (UUID) -> Void)?) {
                self.mode = mode
                self.onPromote = onPromote
            }
        }
        private var flights: [String: Flight] = [:]

        func run(
            key: String, mode: DownloadMode,
            onPromote: (@Sendable (UUID) -> Void)? = nil,
            operation: @escaping @Sendable (_ ticketId: UUID) async throws -> MediaResolveResult
        ) async throws -> MediaResolveResult {
            if Task.isCancelled { throw DownloadFailure(error: .cancelled, retries: 0) }
            let waiter = CancellableWaiter<MediaResolveResult>()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    guard waiter.attach(cont) else { return cont.resume(throwing: DownloadFailure(error: .cancelled, retries: 0)) }
                    if let existing = flights[key] {
                        existing.waiters[waiter.id] = waiter
                        if mode == .userSave && existing.mode == .proactivePrefetch {
                            existing.mode = .userSave
                            KoolearnMediaDownloader.observabilityBox.currentRecorder()?.recordUIEvent(
                                type: .mediaGate,
                                entityType: "media_single_flight",
                                entityId: "flight_promoted",
                                meta: [
                                    "event": "flight_promoted",
                                    "from_mode": "proactive_prefetch",
                                    "to_mode": "user_save",
                                    "waiter_count": "\(existing.waiters.count)",
                                ]
                            )
                            existing.onPromote?(existing.ticketId)
                        }
                        return
                    }
                    let flight = Flight(mode: mode, onPromote: onPromote)
                    flight.waiters[waiter.id] = waiter
                    flights[key] = flight
                    let flightId = flight.id
                    let ticketId = flight.ticketId
                    flight.task = Task { [weak self] in
                        let result: Result<MediaResolveResult, Error>
                        do { result = .success(try await operation(ticketId)) }
                        catch {
                            let df = KoolearnMediaDownloader.mapDownloadFailure(error)
                            result = .failure(FlightFailure(underlying: df.error, retries: df.retries, executedMode: mode))
                        }
                        await self?.completeFlight(key: key, flightId: flightId, result: result)
                    }
                }
            } onCancel: {
                if waiter.markCancelled() { Task(priority: .utility) { await self.cancelWaiter(key: key, waiterId: waiter.id) } }
            }
        }

        private func cancelWaiter(key: String, waiterId: UUID) {
            guard let flight = flights[key], let removed = flight.waiters.removeValue(forKey: waiterId) else { return }
            removed.finish(with: .failure(DownloadFailure(error: .cancelled, retries: 0)))
            if flight.waiters.isEmpty { flights.removeValue(forKey: key); flight.task?.cancel() }
        }

        private func completeFlight(key: String, flightId: UUID, result: Result<MediaResolveResult, Error>) {
            guard let flight = flights[key], flight.id == flightId else { return }
            flights.removeValue(forKey: key)
            flight.waiters.values.forEach { $0.finish(with: result) }
            flight.waiters.removeAll()
        }
    }

    private actor MediaDownloadGate {
        private struct GateWaiter {
            let ticketId: UUID
            let waiter: CancellableWaiter<DownloadMode>
        }

        private let observabilityBox: WeakObservabilityBox
        private var active: [DownloadMode: Int] = [.proactivePrefetch: 0, .userSave: 0]
        private var waiters: [DownloadMode: [GateWaiter]] = [.proactivePrefetch: [], .userSave: []]
        private var promotedTickets: Set<UUID> = []
        private var sleepingProactiveTickets: [UUID: CancellableWaiter<Void>] = [:]
        private var proactiveWaiterObservers: [CancellableWaiter<Void>] = []
        private var consecutiveForbiddenCount = 0, budgetExhaustedAlerted = false
        private var proactiveCooldownUntil: Date = .distantPast, lastProactiveFinishedAt: Date = .distantPast, lastBudgetAlertAt: Date = .distantPast
        private var recentProactiveTimestamps: [Date] = []

        init(observabilityBox: WeakObservabilityBox) { self.observabilityBox = observabilityBox }

        private func count(_ mode: DownloadMode) -> Int { active[mode] ?? 0 }
        func shouldSkipProactiveBatch() -> Bool { proactiveRejectionError(now: Date(), recordAlert: true) != nil }
        func isInProactiveCooldown(now: Date = Date()) -> Bool { now < proactiveCooldownUntil }

        func promote(ticketId: UUID) {
            promotedTickets.insert(ticketId)
            if let idx = waiters[.proactivePrefetch]?.firstIndex(where: { $0.ticketId == ticketId }),
               let entry = waiters[.proactivePrefetch]?.remove(at: idx)
            {
                waiters[.userSave, default: []].insert(entry, at: 0)
                drainWaiters(now: Date())
            }
            if let sleeper = sleepingProactiveTickets.removeValue(forKey: ticketId) {
                sleeper.finish(with: .success(()))
            }
        }

        func waitUntilProactiveWaiterQueued(timeout: Duration = .seconds(2)) async -> Bool {
            if !(waiters[.proactivePrefetch]?.isEmpty ?? true) { return true }
            let observer = CancellableWaiter<Void>()
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout, clock: .suspending)
                await self?.expireProactiveWaiterObserver(id: observer.id)
            }
            defer { timeoutTask.cancel() }
            return (try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                guard observer.attach(cont) else { return cont.resume(throwing: DownloadError.cancelled) }
                if !(waiters[.proactivePrefetch]?.isEmpty ?? true) {
                    return observer.finish(with: .success(()))
                }
                proactiveWaiterObservers.append(observer)
            }) != nil
        }

        private func expireProactiveWaiterObserver(id: UUID) {
            if let idx = proactiveWaiterObservers.firstIndex(where: { $0.id == id }) {
                proactiveWaiterObservers.remove(at: idx).finish(with: .failure(DownloadError.timeout))
            }
        }

        func withGate<T: Sendable>(
            mode: DownloadMode, host: String = "", ticketId: UUID = UUID(),
            operation: @escaping @Sendable () async throws -> T
        ) async throws -> T {
            let grantedMode = try await acquire(mode: mode, ticketId: ticketId)
            do {
                if grantedMode == .proactivePrefetch && !promotedTickets.contains(ticketId) {
                    if lastProactiveFinishedAt != .distantPast {
                        let rem = Double.random(in: 0.5...0.9) - Date().timeIntervalSince(lastProactiveFinishedAt)
                        if rem > 0 { try await sleepProactivePacing(seconds: rem, ticketId: ticketId) }
                    }
                    if Task.isCancelled { throw DownloadError.cancelled }
                    if !promotedTickets.contains(ticketId) {
                        let now = Date()
                        if let rejection = proactiveRejectionError(now: now, recordAlert: true) { throw rejection }
                        recentProactiveTimestamps.append(now)
                    }
                }
                let value = try await operation()
                promotedTickets.remove(ticketId)
                release(mode: grantedMode, succeeded: true, host: host)
                return value
            } catch {
                promotedTickets.remove(ticketId)
                let unwrapped = (error as? DownloadFailure)?.error ?? (error as? DownloadError)
                release(mode: grantedMode, succeeded: false, error: unwrapped, host: host)
                throw error is CancellationError ? DownloadError.cancelled : error
            }
        }

        private func sleepProactivePacing(seconds: TimeInterval, ticketId: UUID) async throws {
            if promotedTickets.contains(ticketId) { return }
            if Task.isCancelled { throw DownloadError.cancelled }
            let sleeper = CancellableWaiter<Void>()
            let sleepTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds), clock: .suspending)
                await self?.finishProactiveSleep(ticketId: ticketId)
            }
            defer { sleepTask.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    guard sleeper.attach(cont) else { return cont.resume(throwing: DownloadError.cancelled) }
                    if promotedTickets.contains(ticketId) {
                        return sleeper.finish(with: .success(()))
                    }
                    sleepingProactiveTickets[ticketId] = sleeper
                }
            } onCancel: {
                if sleeper.markCancelled() {
                    Task(priority: .utility) { await self.cancelProactiveSleep(ticketId: ticketId) }
                }
            }
        }

        private func finishProactiveSleep(ticketId: UUID) {
            sleepingProactiveTickets.removeValue(forKey: ticketId)?.finish(with: .success(()))
        }

        private func cancelProactiveSleep(ticketId: UUID) {
            sleepingProactiveTickets.removeValue(forKey: ticketId)?.finish(with: .failure(DownloadError.cancelled))
        }

        private var hasUserSaveSlot: Bool { (count(.userSave) + count(.proactivePrefetch)) < 2 }
        private var hasProactiveSlot: Bool { count(.proactivePrefetch) < 1 && count(.userSave) == 0 && (waiters[.userSave]?.isEmpty ?? true) }

        private func canAcquireImmediately(mode: DownloadMode, now: Date) throws -> Bool {
            if mode == .proactivePrefetch {
                if let rejection = proactiveRejectionError(now: now, recordAlert: true) { throw rejection }
                return hasProactiveSlot
            }
            return hasUserSaveSlot
        }

        private func grantOrCancel(_ waiter: CancellableWaiter<DownloadMode>, mode: DownloadMode) {
            if let activeCont = waiter.claim(onlyIfActive: true) {
                active[mode, default: 0] += 1
                activeCont.resume(returning: mode)
            } else {
                waiter.finish(with: .failure(DownloadError.cancelled))
            }
        }

        private func acquire(mode: DownloadMode, ticketId: UUID) async throws -> DownloadMode {
            if Task.isCancelled {
                promotedTickets.remove(ticketId)
                throw DownloadError.cancelled
            }
            let effectiveMode: DownloadMode = (mode == .proactivePrefetch && promotedTickets.contains(ticketId)) ? .userSave : mode
            if try canAcquireImmediately(mode: effectiveMode, now: Date()) {
                active[effectiveMode, default: 0] += 1
                return effectiveMode
            }
            let waiter = CancellableWaiter<DownloadMode>()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    guard waiter.attach(cont) else { return cont.resume(throwing: DownloadError.cancelled) }
                    let currentMode: DownloadMode = (mode == .proactivePrefetch && promotedTickets.contains(ticketId)) ? .userSave : mode
                    do {
                        if try canAcquireImmediately(mode: currentMode, now: Date()) {
                            return grantOrCancel(waiter, mode: currentMode)
                        }
                    } catch {
                        promotedTickets.remove(ticketId)
                        return waiter.finish(with: .failure(error))
                    }
                    waiters[currentMode, default: []].append(GateWaiter(ticketId: ticketId, waiter: waiter))
                    if currentMode == .proactivePrefetch && !proactiveWaiterObservers.isEmpty {
                        let observers = proactiveWaiterObservers
                        proactiveWaiterObservers.removeAll(keepingCapacity: false)
                        observers.forEach { $0.finish(with: .success(())) }
                    }
                }
            } onCancel: {
                if waiter.markCancelled() {
                    Task(priority: .utility) { await self.cancelWaiter(id: waiter.id, ticketId: ticketId) }
                }
            }
        }

        private func cancelWaiter(id: UUID, ticketId: UUID) {
            promotedTickets.remove(ticketId)
            for bucketMode in [DownloadMode.userSave, DownloadMode.proactivePrefetch] {
                if let idx = waiters[bucketMode]?.firstIndex(where: { $0.waiter.id == id }) {
                    waiters[bucketMode]?.remove(at: idx).waiter.finish(with: .failure(DownloadError.cancelled))
                    return
                }
            }
        }

        private func applyCooldown(
            seconds: TimeInterval, now: Date, reason: String, httpStatus: Int, host: String, mode: DownloadMode
        ) {
            proactiveCooldownUntil = max(proactiveCooldownUntil, now.addingTimeInterval(seconds))
            let abortedCount = waiters[.proactivePrefetch]?.count ?? 0
            abortProactiveWaiters(with: .proactivePaused)
            let safeHost = host.isEmpty ? "unknown" : ObsSanitizer.sanitizeText(host, maxLength: 128), cooldownSec = Int(seconds.rounded())
            KoolearnMediaDownloader.logger.warning(
                "MediaDownloadGate cooldown triggered (reason=\(reason, privacy: .public), status=\(httpStatus), cooldown_s=\(cooldownSec), host=\(safeHost, privacy: .public), aborted_waiters=\(abortedCount))"
            )
            observabilityBox.emitGateEvent(
                entityId: reason,
                meta: [
                    "event": "cooldown_triggered", "reason": reason, "http_status": "\(httpStatus)",
                    "cooldown_sec": "\(cooldownSec)", "consecutive_403": "\(consecutiveForbiddenCount)",
                    "aborted_waiters": "\(abortedCount)", "mode": mode == .proactivePrefetch ? "proactive_prefetch" : "user_save", "host": safeHost,
                ],
                errorMessage: "Media gate cooldown \(cooldownSec)s triggered by HTTP \(httpStatus) on \(safeHost)"
            )
        }

        private func release(mode: DownloadMode, succeeded: Bool, error: DownloadError? = nil, host: String = "") {
            let now = Date()
            active[mode] = max(0, count(mode) - 1)
            if mode == .proactivePrefetch { lastProactiveFinishedAt = now }
            if succeeded { consecutiveForbiddenCount = 0 }
            else if case .httpStatus(let code, let retryAfter) = error {
                if code == 429 { applyCooldown(seconds: max(15 * 60, retryAfter ?? 0), now: now, reason: "cooldown_429", httpStatus: code, host: host, mode: mode) }
                else if code == 401 { applyCooldown(seconds: 5 * 60, now: now, reason: "cooldown_401", httpStatus: code, host: host, mode: mode) }
                else if code == 403 {
                    consecutiveForbiddenCount += 1
                    if consecutiveForbiddenCount >= 2 { applyCooldown(seconds: 5 * 60, now: now, reason: "cooldown_403_streak", httpStatus: code, host: host, mode: mode) }
                }
            }
            drainWaiters(now: now)
        }

        private func drainWaiters(now: Date) {
            while hasUserSaveSlot, let entry = popWaiter(for: .userSave) { grantOrCancel(entry.waiter, mode: .userSave) }
            if let rejection = proactiveRejectionError(now: now, recordAlert: true) { return abortProactiveWaiters(with: rejection) }
            while hasProactiveSlot, let entry = popWaiter(for: .proactivePrefetch) { grantOrCancel(entry.waiter, mode: .proactivePrefetch) }
        }

        private func popWaiter(for mode: DownloadMode) -> GateWaiter? {
            waiters[mode]?.isEmpty == false ? waiters[mode]?.removeFirst() : nil
        }

        private func abortProactiveWaiters(with error: DownloadError) {
            let pending = waiters[.proactivePrefetch] ?? []
            waiters[.proactivePrefetch] = []
            pending.forEach { entry in
                promotedTickets.remove(entry.ticketId)
                entry.waiter.finish(with: .failure(error))
            }
        }

        private func proactiveRejectionError(now: Date, recordAlert: Bool = false) -> DownloadError? {
            if now < proactiveCooldownUntil { return .proactivePaused }
            recentProactiveTimestamps.removeAll { now.timeIntervalSince($0) > 300 }
            if recentProactiveTimestamps.count >= 15 {
                if recordAlert && (!budgetExhaustedAlerted || now.timeIntervalSince(lastBudgetAlertAt) >= 60.0) {
                    budgetExhaustedAlerted = true; lastBudgetAlertAt = now
                    let count = recentProactiveTimestamps.count
                    KoolearnMediaDownloader.logger.warning("MediaDownloadGate proactive 5-minute budget exhausted (recent_count=\(count), limit=15)")
                    observabilityBox.emitGateEvent(
                        entityId: "proactive_budget_exhausted",
                        meta: ["event": "budget_exhausted", "reason": "proactive_budget_exhausted", "window_sec": "300", "budget_limit": "15", "recent_count": "\(count)"],
                        errorMessage: "Proactive media prefetch budget exhausted (\(count)/15 in 300s)"
                    )
                }
                return .proactiveBudgetExhausted
            }
            budgetExhaustedAlerted = false
            return nil
        }
    }

    private typealias BatchJob<Tag: Sendable> = (tag: Tag, url: URL, kind: AttachmentKind)

    private enum DownloadError: Error, LocalizedError, Sendable {
        case hostNotAllowed(String), excludedMedia(String), httpStatus(Int, retryAfter: TimeInterval?), payloadTooLarge(Int)
        case invalidMagicBytes, timeout, cancelled, proactivePaused, proactiveBudgetExhausted
        case network(String), storage(String)

        var errorCode: String {
            switch self {
            case .hostNotAllowed: "host_not_allowed"
            case .excludedMedia: "excluded_media"
            case .httpStatus: "http_status"
            case .payloadTooLarge: "payload_too_large"
            case .invalidMagicBytes: "invalid_magic_bytes"
            case .timeout: "timeout"
            case .cancelled: "cancelled"
            case .proactivePaused: "proactive_paused"
            case .proactiveBudgetExhausted: "proactive_budget_exhausted"
            case .network: "network"
            case .storage: "storage"
            }
        }
        var httpStatusCode: Int? { if case .httpStatus(let code, _) = self { code } else { nil } }
        var isTransientRetryable: Bool {
            switch self {
            case .network, .timeout: true
            case .httpStatus(let code, _): code == 408 || (500...599).contains(code)
            default: false
            }
        }
        var isUpgradeableFromProactive: Bool {
            switch self {
            case .proactivePaused, .proactiveBudgetExhausted, .cancelled: true
            default: isTransientRetryable
            }
        }
        var errorDescription: String? {
            switch self {
            case .hostNotAllowed(let host): "Disallowed media host: \(host)"
            case .excludedMedia(let path): "Excluded media path: \(path)"
            case .httpStatus(let code, _): "Unexpected HTTP status \(code)"
            case .payloadTooLarge(let limit): "Media exceeded safety cap (\(limit) bytes)"
            case .invalidMagicBytes: "Media payload failed magic-byte validation"
            case .timeout: "Media request timed out"
            case .cancelled: "Download cancelled"
            case .proactivePaused: "Proactive media cloning paused during anti-ban cooldown"
            case .proactiveBudgetExhausted: "Proactive media cloning budget reached for current window"
            case .network(let message): "Network error: \(message)"
            case .storage(let message): "Attachment store error: \(message)"
            }
        }
    }

    private struct UniqueDownloadJob: Sendable {
        let key: String
        let url: URL
        let kind: AttachmentKind
    }

    private struct UniqueDownloadOutcome: Sendable {
        let key: String
        let result: Result<MediaResolveResult, DownloadFailure>
    }

    private static func downloadUnique(
        _ uniqueJobs: [UniqueDownloadJob],
        sourceUrl: String, attachmentStore: AttachmentStore
    ) async -> [String: Result<MediaResolveResult, DownloadFailure>] {
        let ctx: DownloadContext = (resolveReferer(from: sourceUrl), await fetchWebKitCookies(), attachmentStore, { await fetchWebKitCookies() })
        var resultByKey: [String: Result<MediaResolveResult, DownloadFailure>] = [:]
        await runBoundedWorkerPool(
            uniqueJobs,
            maxConcurrency: maxConcurrency,
            operation: { item in
                do {
                    let resolved = try await resolveOrDownloadSingle(url: item.url, kind: item.kind, context: ctx, mode: .userSave)
                    return UniqueDownloadOutcome(key: item.key, result: .success(resolved))
                } catch {
                    return UniqueDownloadOutcome(key: item.key, result: .failure(mapDownloadFailure(error)))
                }
            },
            onResult: { outcome in
                resultByKey[outcome.key] = outcome.result
                return true
            }
        )
        return resultByKey
    }

    private static func runSingleFlightWithModeUpgrade(
        coordinator: SingleFlightMediaCoordinator, key: String, mode: DownloadMode,
        onPromote: (@Sendable (UUID) -> Void)? = nil,
        retryDelay: Duration = transientRetryDelay,
        performAttempt: @escaping @Sendable (_ effectiveMode: DownloadMode, _ initialAttempt: Int, _ ticketId: UUID) async throws -> MediaResolveResult
    ) async throws -> MediaResolveResult {
        do {
            return try await coordinator.run(key: key, mode: mode, onPromote: onPromote) { ticketId in
                try await performAttempt(mode, 0, ticketId)
            }
        } catch let flightFailure as FlightFailure {
            let err = flightFailure.underlying
            if mode == .userSave, flightFailure.executedMode == .proactivePrefetch,
               err.isUpgradeableFromProactive, !Task.isCancelled {
                if err.isTransientRetryable && retryDelay > .zero {
                    try? await Task.sleep(for: retryDelay, clock: .suspending)
                    if Task.isCancelled { throw DownloadFailure(error: .cancelled, retries: flightFailure.retries) }
                }
                return try await performAttempt(.userSave, err.isTransientRetryable ? 1 : 0, UUID())
            }
            throw DownloadFailure(error: err, retries: flightFailure.retries)
        }
    }

    public static func verifySingleFlightUserSaveCoalescedRetry() async -> (
        proactiveFailed: Bool, userSaveSucceeded: Bool, userSaveResult: String, totalAttempts: Int
    ) {
        let localCoordinator = SingleFlightMediaCoordinator()
        let key = "verify-singleflight-\(UUID().uuidString)"
        actor Counter { var value = 0; func next() -> Int { value += 1; return value } }
        let counter = Counter()
        @Sendable func invoke(_ mode: DownloadMode) async throws -> String {
            let res = try await runSingleFlightWithModeUpgrade(
                coordinator: localCoordinator, key: key, mode: mode, retryDelay: .milliseconds(5)
            ) { effectiveMode, initialAttempt, _ in
                var attempt = initialAttempt
                while await counter.next() == 1 {
                    try? await Task.sleep(for: .milliseconds(60), clock: .suspending)
                    let err = DownloadError.httpStatus(503, retryAfter: nil)
                    if effectiveMode == .userSave && attempt < 1 && err.isTransientRetryable {
                        attempt += 1
                        continue
                    }
                    throw err
                }
                return MediaResolveResult(path: "attachments/audio/coalesced_retry_ok.ogg", fromCache: false)
            }
            return res.path
        }
        async let proactiveOutcome: Bool = (try? await invoke(.proactivePrefetch)) == nil
        try? await Task.sleep(for: .milliseconds(15), clock: .suspending)
        do {
            let saved = try await invoke(.userSave)
            return (await proactiveOutcome, true, saved, await counter.value)
        } catch {
            return (await proactiveOutcome, false, error.localizedDescription, await counter.value)
        }
    }

    public static func verifySingleFlightPriorityPromotion() async -> (
        promotedBeforeBlockerFinished: Bool, userSaveResult: String, totalAttempts: Int
    ) {
        let localCoordinator = SingleFlightMediaCoordinator()
        let localGate = MediaDownloadGate(observabilityBox: WeakObservabilityBox())
        let key = "verify-promote-\(UUID().uuidString)"
        actor State {
            var blockerEntered = false
            var blockerEnteredWaiters: [CheckedContinuation<Void, Never>] = []
            var blockerReleased = false
            var blockerReleaseWaiter: CancellableWaiter<Void>?
            var blockerFinished = false
            var promotedCompletedBeforeBlocker = false
            var attempts = 0

            func markBlockerEntered() {
                blockerEntered = true
                let waiters = blockerEnteredWaiters
                blockerEnteredWaiters.removeAll(keepingCapacity: false)
                waiters.forEach { $0.resume() }
            }

            func waitForBlockerEntered() async {
                if blockerEntered { return }
                await withCheckedContinuation { cont in
                    if blockerEntered { cont.resume() }
                    else { blockerEnteredWaiters.append(cont) }
                }
            }

            func waitForBlockerRelease(timeout: Duration = .seconds(2)) async {
                if blockerReleased { return }
                let waiter = CancellableWaiter<Void>()
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout, clock: .suspending)
                    await self?.releaseBlocker()
                }
                defer {
                    timeoutTask.cancel()
                    if blockerReleaseWaiter?.id == waiter.id { blockerReleaseWaiter = nil }
                }
                _ = try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    guard waiter.attach(cont) else { return cont.resume(returning: ()) }
                    if blockerReleased { return waiter.finish(with: .success(())) }
                    blockerReleaseWaiter = waiter
                }
            }

            func releaseBlocker() {
                blockerReleased = true
                blockerReleaseWaiter?.finish(with: .success(()))
                blockerReleaseWaiter = nil
            }

            func markBlockerDone() { blockerFinished = true }
            func recordAttempt() {
                attempts += 1
                if !blockerFinished { promotedCompletedBeforeBlocker = true }
            }
        }
        let state = State()
        let blockerTask = Task {
            try? await localGate.withGate(mode: .userSave, host: "blocker.koocdn.com") {
                await state.markBlockerEntered()
                await state.waitForBlockerRelease(timeout: .seconds(2))
                await state.markBlockerDone()
            }
        }
        await state.waitForBlockerEntered()
        @Sendable func invoke(_ mode: DownloadMode) async throws -> String {
            let res = try await runSingleFlightWithModeUpgrade(
                coordinator: localCoordinator, key: key, mode: mode,
                onPromote: { ticketId in Task { await localGate.promote(ticketId: ticketId) } },
                retryDelay: .milliseconds(5)
            ) { effectiveMode, _, ticketId in
                try await localGate.withGate(mode: effectiveMode, host: "promo.koocdn.com", ticketId: ticketId) {
                    await state.recordAttempt()
                    return MediaResolveResult(path: "attachments/audio/promoted_ok.mp3", fromCache: false)
                }
            }
            return res.path
        }
        let proactiveTask = Task { try? await invoke(.proactivePrefetch) }
        let proactiveQueued = await localGate.waitUntilProactiveWaiterQueued(timeout: .seconds(2))
        let savedPath = (try? await invoke(.userSave)) ?? ""
        await state.releaseBlocker()
        _ = await proactiveTask.value
        _ = await blockerTask.value
        let promoted = await state.promotedCompletedBeforeBlocker
        let attempts = await state.attempts
        if !promoted {
            let blockerDone = await state.blockerFinished
            print(
                "[verifySingleFlightPriorityPromotion] unexpected failure: proactiveQueued=\(proactiveQueued) "
                    + "blockerDone=\(blockerDone) attempts=\(attempts) savedPath=\(savedPath)"
            )
        }
        return (promoted, savedPath, attempts)
    }

    public static func verifyAuthRefreshBeforeCooldown() async -> (
        succeededAfterRefresh: Bool, refreshCalls: Int, gateInCooldownAfterSuccess: Bool
    ) {
        let localGate = MediaDownloadGate(observabilityBox: WeakObservabilityBox())
        let testURL = URL(string: "https://chuguo-cos.koocdn.com/ielts/auth_refresh_test.mp3")!
        let staleCookie = HTTPCookie(properties: [
            .domain: ".koocdn.com", .path: "/", .name: "sid", .value: "expired_token", .secure: "TRUE",
        ])!
        let freshCookie = HTTPCookie(properties: [
            .domain: ".koocdn.com", .path: "/", .name: "sid", .value: "fresh_token", .secure: "TRUE",
        ])!
        actor MockState {
            let freshCookie: HTTPCookie
            var refreshCalls = 0
            init(freshCookie: HTTPCookie) { self.freshCookie = freshCookie }
            func refresh() -> [HTTPCookie] { refreshCalls += 1; return [freshCookie] }
        }
        let mock = MockState(freshCookie: freshCookie)
        let succeeded: Bool = (try? await localGate.withGate(mode: .userSave, host: "chuguo-cos.koocdn.com") {
            try await executeWithCookieRefreshRetry(
                url: testURL, initialCookies: [staleCookie], mode: .userSave, initialAttempt: 0,
                cookieProvider: { await mock.refresh() },
                performFetch: { cookies in
                    let matched = matchingCookies(for: testURL, from: cookies)
                    if matched.first?.value == "fresh_token" { return "attachments/audio/refreshed.mp3" }
                    throw DownloadError.httpStatus(401, retryAfter: nil)
                }
            )
        }) != nil
        let inCooldown = await localGate.isInProactiveCooldown()
        return (succeeded, await mock.refreshCalls, inCooldown)
    }

    public static func verifyTransientRetryTelemetry() async -> (succeededAfterRetry: Bool, attempts: Int) {
        let testURL = URL(string: "https://chuguo-cos.koocdn.com/ielts/transient_retry_test.mp3")!
        actor Counter {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let counter = Counter()
        let succeeded: Bool = (try? await executeWithCookieRefreshRetry(
            url: testURL, initialCookies: [], mode: .userSave, initialAttempt: 0,
            cookieProvider: { [] },
            performFetch: { _ in
                if await counter.next() == 1 {
                    throw DownloadError.httpStatus(503, retryAfter: 0.01)
                }
                return "attachments/audio/transient_retry_ok.mp3"
            }
        )) != nil
        return (succeeded, await counter.value)
    }

    public static func verifyParallelSpeakingDurationProbing(
        attachmentStore: AttachmentStore
    ) async -> (
        uniqueProbeCalls: Int,
        maxPerPathProbeCalls: Int,
        peakConcurrency: Int,
        concurrencyCap: Int,
        elapsedMs: Double,
        sequentialFloorMs: Double,
        allDurationsMatched: Bool,
        preservedExistingDurations: Bool
    ) {
        var savedPaths: [String] = []
        for idx in 0..<12 {
            let payload = Data("speaking-probe-sample-\(idx)-\(UUID().uuidString)".utf8)
            guard let rel = try? attachmentStore.saveAttachment(data: payload, kind: .audio, preferredExtension: "mp3") else {
                return (0, 0, 0, maxDurationProbeConcurrency, 0, 0, false, false)
            }
            savedPaths.append(rel)
        }
        var expectedByPath: [String: Double] = [:]
        for (idx, path) in savedPaths.enumerated() {
            expectedByPath[path] = Double(idx + 1) + 0.25
        }
        let questions: [CapturedSpeakingQuestionDraft] = [
            CapturedSpeakingQuestionDraft(part: 1, turnOrder: 1, questionAudioLocalPath: savedPaths[0], userAudioLocalPath: savedPaths[1]),
            CapturedSpeakingQuestionDraft(part: 1, turnOrder: 2, questionAudioLocalPath: savedPaths[2], userAudioLocalPath: savedPaths[3]),
            CapturedSpeakingQuestionDraft(part: 1, turnOrder: 3, questionAudioLocalPath: savedPaths[4], userAudioLocalPath: savedPaths[5]),
            CapturedSpeakingQuestionDraft(part: 2, turnOrder: 4, questionAudioLocalPath: savedPaths[6], userAudioLocalPath: savedPaths[7]),
            CapturedSpeakingQuestionDraft(part: 2, turnOrder: 5, questionAudioLocalPath: savedPaths[8], userAudioLocalPath: savedPaths[9]),
            CapturedSpeakingQuestionDraft(part: 3, turnOrder: 6, questionAudioLocalPath: savedPaths[10], userAudioLocalPath: savedPaths[11]),
            CapturedSpeakingQuestionDraft(part: 3, turnOrder: 7, questionAudioLocalPath: savedPaths[0], userAudioLocalPath: savedPaths[1]),
            CapturedSpeakingQuestionDraft(
                part: 3, turnOrder: 8,
                questionAudioLocalPath: savedPaths[2], questionAudioDurationSec: 12.5,
                userAudioLocalPath: savedPaths[3], userAudioDurationSec: 23.4
            ),
        ]
        let draft = CapturedSpeakingDraft(
            topicTitle: "Parallel Duration Probe Verification",
            partScope: "Part 1-3",
            questions: questions,
            sourceUrl: "https://liuxue.koolearn.com/ielts/speaking/result/?id=9901"
        )
        actor ProbeTracker {
            var totalCalls = 0
            var perPathCounts: [String: Int] = [:]
            var active = 0
            var peak = 0
            func begin(path: String) {
                totalCalls += 1
                perPathCounts[path, default: 0] += 1
                active += 1
                if active > peak { peak = active }
            }
            func end() {
                active = max(0, active - 1)
            }
            func snapshot() -> (total: Int, maxPerPath: Int, peak: Int) {
                (totalCalls, perPathCounts.values.max() ?? 0, peak)
            }
        }
        let tracker = ProbeTracker()
        let perProbeDelayMs = 45
        let expectedMap = expectedByPath
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let outcome = await cacheMediaIfNeededInternal(
            for: .speaking(draft),
            attachmentStore: attachmentStore,
            durationProbeConcurrency: maxDurationProbeConcurrency,
            durationProber: { path, _ in
                await tracker.begin(path: path)
                try? await Task.sleep(for: .milliseconds(perProbeDelayMs), clock: .suspending)
                await tracker.end()
                return expectedMap[path]
            }
        )
        let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
        let stats = await tracker.snapshot()
        let sequentialFloorMs = Double(savedPaths.count * perProbeDelayMs)
        guard case .speaking(let updated) = outcome.draft, updated.questions.count == questions.count else {
            return (stats.total, stats.maxPerPath, stats.peak, maxDurationProbeConcurrency, elapsedMs, sequentialFloorMs, false, false)
        }
        var allMatched = true
        for idx in 0..<7 {
            let q = updated.questions[idx]
            if q.questionAudioDurationSec != expectedByPath[q.questionAudioLocalPath] { allMatched = false }
            if q.userAudioDurationSec != expectedByPath[q.userAudioLocalPath] { allMatched = false }
        }
        let preserved = updated.questions[7].questionAudioDurationSec == 12.5
            && updated.questions[7].userAudioDurationSec == 23.4
        return (stats.total, stats.maxPerPath, stats.peak, maxDurationProbeConcurrency, elapsedMs, sequentialFloorMs, allMatched, preserved)
    }

    public static func verifyPrefetchPoolSingleCacheLookupAndStopConditions() async -> (
        maxCacheLookupPerUniqueURL: Int,
        dispatchedUncachedCount: Int,
        poolPeakConcurrency: Int,
        stoppedOnProactivePaused: Bool,
        stoppedOnBudgetExhausted: Bool,
        stoppedOnHTTP401: Bool,
        stoppedOnHTTP429: Bool,
        stoppedOnCancellation: Bool,
        continuedOnNonFatalError: Bool
    ) {
        let cachedURL = "https://chuguo-cos.koocdn.com/ielts/prefetch_cached.mp3"
        let uncachedURLs = (0..<6).map { "https://chuguo-cos.koocdn.com/ielts/prefetch_uncached_\($0).mp3" }
        let inputURLs: [(url: String, kind: AttachmentKind)] =
            [(url: cachedURL, kind: .audio)]
            + uncachedURLs.map { (url: $0, kind: .audio) }
            + [(url: uncachedURLs[0], kind: .audio)]

        var lookupCounts: [String: Int] = [:]
        actor PoolTracker {
            var dispatched = 0
            var active = 0
            var peak = 0
            func begin() {
                dispatched += 1
                active += 1
                if active > peak { peak = active }
            }
            func end() {
                active = max(0, active - 1)
            }
            func snapshot() -> (dispatched: Int, peak: Int) { (dispatched, peak) }
        }
        let poolTracker = PoolTracker()
        await prefetchMediaInternal(
            urls: inputURLs,
            sourceUrl: "https://liuxue.koolearn.com/ielts/speaking/result/?id=9902",
            maxConcurrency: maxConcurrency,
            cachedPathLookup: { url in
                lookupCounts[url, default: 0] += 1
                return url == cachedURL ? "attachments/audio/already_cached.mp3" : nil
            },
            shouldSkipBatch: { false },
            makeJobRunner: {
                { _, _ in
                    await poolTracker.begin()
                    try? await Task.sleep(for: .milliseconds(35), clock: .suspending)
                    await poolTracker.end()
                }
            }
        )
        let poolStats = await poolTracker.snapshot()
        let maxLookup = lookupCounts.values.max() ?? 0

        @Sendable func verifyStopTrigger(_ triggerError: Error) async -> Bool {
            let triggerURLs: [(url: String, kind: AttachmentKind)] = (0..<6).map {
                (url: "https://chuguo-cos.koocdn.com/ielts/stop_\(UUID().uuidString)_\($0).mp3", kind: .audio)
            }
            let firstURL = triggerURLs[0].url
            let secondURL = triggerURLs[1].url
            actor StopTracker {
                var startedURLs: [String] = []
                var peerCancelled = false
                func recordStart(_ url: String) { startedURLs.append(url) }
                func markPeerCancelled() { peerCancelled = true }
                func snapshot() -> (started: [String], peerCancelled: Bool) { (startedURLs, peerCancelled) }
            }
            let stopTracker = StopTracker()
            await prefetchMediaInternal(
                urls: triggerURLs,
                sourceUrl: "https://liuxue.koolearn.com/ielts/speaking/result/?id=9903",
                maxConcurrency: maxConcurrency,
                cachedPathLookup: { _ in nil },
                shouldSkipBatch: { false },
                makeJobRunner: {
                    { url, _ in
                        let raw = url.absoluteString
                        await stopTracker.recordStart(raw)
                        if raw == firstURL {
                            try? await Task.sleep(for: .milliseconds(15), clock: .suspending)
                            throw triggerError
                        }
                        if raw == secondURL {
                            do {
                                try await Task.sleep(for: .seconds(1), clock: .suspending)
                            } catch is CancellationError {
                                await stopTracker.markPeerCancelled()
                                throw CancellationError()
                            }
                        }
                    }
                }
            )
            let snap = await stopTracker.snapshot()
            let queuedNeverStarted = snap.started.allSatisfy { $0 == firstURL || $0 == secondURL }
            return queuedNeverStarted && snap.started.count <= maxConcurrency && snap.peerCancelled
        }

        let stoppedOnPaused = await verifyStopTrigger(DownloadFailure(error: .proactivePaused, retries: 0))
        let stoppedOnBudget = await verifyStopTrigger(DownloadFailure(error: .proactiveBudgetExhausted, retries: 0))
        let stoppedOn401 = await verifyStopTrigger(DownloadFailure(error: .httpStatus(401, retryAfter: nil), retries: 0))
        let stoppedOn429 = await verifyStopTrigger(DownloadFailure(error: .httpStatus(429, retryAfter: nil), retries: 0))
        let stoppedOnCancel = await verifyStopTrigger(CancellationError())

        let nonFatalURLs: [(url: String, kind: AttachmentKind)] = (0..<4).map {
            (url: "https://chuguo-cos.koocdn.com/ielts/nonfatal_\($0).mp3", kind: .audio)
        }
        let failURL = nonFatalURLs[0].url
        actor NonFatalTracker {
            var started = 0
            func record() { started += 1 }
            func count() -> Int { started }
        }
        let nonFatalTracker = NonFatalTracker()
        await prefetchMediaInternal(
            urls: nonFatalURLs,
            sourceUrl: "https://liuxue.koolearn.com/ielts/speaking/result/?id=9904",
            maxConcurrency: maxConcurrency,
            cachedPathLookup: { _ in nil },
            shouldSkipBatch: { false },
            makeJobRunner: {
                { url, _ in
                    await nonFatalTracker.record()
                    if url.absoluteString == failURL {
                        throw DownloadFailure(error: .httpStatus(404, retryAfter: nil), retries: 0)
                    }
                }
            }
        )
        let continuedOnNonFatal = (await nonFatalTracker.count()) == nonFatalURLs.count

        return (
            maxLookup,
            poolStats.dispatched,
            poolStats.peak,
            stoppedOnPaused,
            stoppedOnBudget,
            stoppedOn401,
            stoppedOn429,
            stoppedOnCancel,
            continuedOnNonFatal
        )
    }

    private static func resolveOrDownloadSingle(
        url: URL, kind: AttachmentKind, context: DownloadContext, mode: DownloadMode
    ) async throws -> MediaResolveResult {
        guard isAllowedMediaURL(url) else {
            throw DownloadFailure(error: .hostNotAllowed(url.host(percentEncoded: false) ?? url.absoluteString), retries: 0)
        }
        if kind == .audio && isExcludedSpeakingAudioURL(url) {
            throw DownloadFailure(error: .excludedMedia(url.path(percentEncoded: false)), retries: 0)
        }
        let canonicalKey = canonicalMediaLookupKey(for: url)
        var attachmentsPath = context.store.attachmentsDirectoryURL.path(percentEncoded: false)
        while attachmentsPath.count > 1 && attachmentsPath.hasSuffix("/") {
            attachmentsPath.removeLast()
        }
        let flightKey = "\(attachmentsPath)|\(canonicalKey)"
        if let memoized = resolvedURLCache.get(key: flightKey) {
            if context.store.existingFileURL(forRelativePath: memoized) != nil {
                ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)
                return MediaResolveResult(path: memoized, fromCache: true)
            }
            resolvedURLCache.remove(key: flightKey)
        }
        if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) {
            let evicted = resolvedURLCache.set(key: flightKey, value: existing)
            ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true, eviction: evicted > 0)
            return MediaResolveResult(path: existing, fromCache: true)
        }
        let host = sanitizedHostAndPath(from: url).host
        do {
            let resolved = try await runSingleFlightWithModeUpgrade(
                coordinator: singleFlight, key: flightKey, mode: mode,
                onPromote: { ticketId in Task { await downloadGate.promote(ticketId: ticketId) } }
            ) { effectiveMode, initialAttempt, ticketId in
                if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) {
                    return MediaResolveResult(path: existing, fromCache: true)
                }
                return try await downloadGate.withGate(mode: effectiveMode, host: host, ticketId: ticketId) {
                    if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) {
                        return MediaResolveResult(path: existing, fromCache: true)
                    }
                    let savedPath = try await downloadAndStore(
                        url: url, kind: kind, context: context, mode: effectiveMode, initialAttempt: initialAttempt
                    )
                    return MediaResolveResult(path: savedPath, fromCache: false)
                }
            }
            let evicted = resolvedURLCache.set(key: flightKey, value: resolved.path)
            ObsQueryRuntimeTracker.shared.recordMediaCache(hit: resolved.fromCache, eviction: evicted > 0)
            return resolved
        } catch {
            ObsQueryRuntimeTracker.shared.recordMediaCache(hit: false)
            throw error
        }
    }

    private struct CookieIdentity: Equatable {
        let name, value, domain, path: String
        let isSecure: Bool
    }

    private static func cookieSignature(for url: URL, cookies: [HTTPCookie]) -> [CookieIdentity] {
        matchingCookies(for: url, from: cookies)
            .map { CookieIdentity(name: $0.name, value: $0.value, domain: $0.domain.lowercased(), path: $0.path, isSecure: $0.isSecure) }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                if lhs.domain != rhs.domain { return lhs.domain < rhs.domain }
                return lhs.path < rhs.path
            }
    }

    private static func executeWithCookieRefreshRetry<T>(
        url: URL, initialCookies: [HTTPCookie], mode: DownloadMode, initialAttempt: Int,
        cookieProvider: @Sendable () async -> [HTTPCookie],
        performFetch: (_ cookies: [HTTPCookie]) async throws -> T
    ) async throws -> T {
        var activeCookies = initialCookies
        var didRefreshCookies = false
        var attempt = initialAttempt
        var retries = max(0, initialAttempt)
        var cookieRefreshCount = 0
        var transientRetryCount = 0
        var totalBackoffMs = 0.0
        var lastRetryErrorCode: String?
        var lastRetryHttpStatus: Int?

        func emitRetryTelemetry(succeeded: Bool, finalError: DownloadError? = nil) {
            guard retries > 0, let recorder = observabilityBox.currentRecorder() else { return }
            let hp = sanitizedHostAndPath(from: url)
            let code = finalError?.errorCode ?? lastRetryErrorCode ?? (cookieRefreshCount > 0 ? "cookie_refresh_retry" : "media_retry")
            let outcome = succeeded ? "succeeded" : "failed"
            var extra: [String: String] = [
                "mode": mode == .proactivePrefetch ? "proactive_prefetch" : "user_save",
                "outcome": outcome,
                "host": hp.host,
                "path": hp.path,
                "retries": "\(retries)",
                "auth_refresh_count": "\(cookieRefreshCount)",
                "transient_retry_count": "\(transientRetryCount)",
                "backoff_ms": String(format: "%.2f", totalBackoffMs),
            ]
            if let status = finalError?.httpStatusCode ?? lastRetryHttpStatus {
                extra["http_status"] = "\(status)"
            }
            recorder.recordErrorAndRecovery(
                category: .media,
                source: "KoolearnMediaDownloader",
                code: code,
                message: "Media download \(outcome) after \(retries) retry attempt(s) on \(hp.host)",
                recovery: .retry,
                extra: extra
            )
            if totalBackoffMs > 0 {
                recorder.recordPerfSample(
                    kind: .capture,
                    metricName: "media_retry_backoff_ms",
                    value: (totalBackoffMs * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: extra
                )
            }
        }

        while true {
            do {
                if Task.isCancelled { throw DownloadError.cancelled }
                let result = try await performFetch(activeCookies)
                emitRetryTelemetry(succeeded: true)
                return result
            } catch let err as DownloadError {
                if case .httpStatus(let code, _) = err, (code == 401 || code == 403), !didRefreshCookies, !Task.isCancelled {
                    didRefreshCookies = true
                    let prevSig = cookieSignature(for: url, cookies: activeCookies)
                    let refreshed = await cookieProvider()
                    let nextSig = cookieSignature(for: url, cookies: refreshed)
                    if !nextSig.isEmpty && nextSig != prevSig {
                        activeCookies = refreshed
                        cookieRefreshCount += 1
                        retries += 1
                        lastRetryErrorCode = err.errorCode
                        lastRetryHttpStatus = code
                        let host = sanitizedHostAndPath(from: url).host
                        logger.info("Refreshed WebKit cookies after HTTP \(code) on \(host, privacy: .public); retrying once before cooldown")
                        continue
                    }
                }
                guard mode == .userSave && attempt < transientRetryDelays.count && err.isTransientRetryable && !Task.isCancelled else {
                    if case .cancelled = err { throw DownloadFailure(error: err, retries: retries) }
                    emitRetryTelemetry(succeeded: false, finalError: err)
                    throw DownloadFailure(error: err, retries: retries)
                }
                let baseDelay = transientRetryDelays[attempt]
                let delay: Duration = if case .httpStatus(_, let retryAfter) = err, let retryAfter, retryAfter > 0 {
                    .seconds(min(retryAfter, 3.0))
                } else { baseDelay * Double.random(in: 1.0...1.25) }
                attempt += 1; retries += 1; transientRetryCount += 1
                lastRetryErrorCode = err.errorCode
                lastRetryHttpStatus = err.httpStatusCode
                let sleepStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                try? await Task.sleep(for: delay, clock: .suspending)
                totalBackoffMs += Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- sleepStartNs) / 1_000_000.0
                if Task.isCancelled { throw DownloadFailure(error: .cancelled, retries: retries) }
            }
        }
    }

    private static func downloadAndStore(
        url: URL, kind: AttachmentKind, context: DownloadContext, mode: DownloadMode, initialAttempt: Int = 0
    ) async throws -> String {
        try await executeWithCookieRefreshRetry(
            url: url, initialCookies: context.cookies, mode: mode, initialAttempt: initialAttempt,
            cookieProvider: context.cookieProvider
        ) { activeCookies in
            guard isAllowedMediaURL(url) else { throw DownloadError.hostNotAllowed(url.host(percentEncoded: false) ?? url.absoluteString) }
            if kind == .audio && isExcludedSpeakingAudioURL(url) { throw DownloadError.excludedMedia(url.path(percentEncoded: false)) }
            if Task.isCancelled { throw DownloadError.cancelled }
            var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: requestTimeoutSeconds)
            request.httpMethod = "GET"
            let accept = kind == .audio
                ? "audio/mpeg, audio/mp4, audio/aac, audio/wav, audio/ogg, audio/*;q=0.9, */*;q=0.5"
                : "image/webp, image/png, image/jpeg, image/gif, image/*;q=0.9, */*;q=0.5"
            for (field, val) in [
                ("Referer", context.referer), ("User-Agent", KoolearnWebController.desktopSafariUserAgent),
                ("Accept-Language", "zh-CN,zh-Hans;q=0.9"), ("Accept", accept),
            ] { request.setValue(val, forHTTPHeaderField: field) }
            let matched = matchingCookies(for: url, from: activeCookies)
            if !matched.isEmpty,
               let cookieHeader = HTTPCookie.requestHeaderFields(with: matched)["Cookie"], !cookieHeader.isEmpty {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            let maxBytes = kind == .audio ? (60 * 1024 * 1024) : (10 * 1024 * 1024)
            let tempFileURL: URL
            do {
                tempFileURL = try context.store.prepareStreamingTempFileURL(prefix: kind.rawValue)
            } catch {
                let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
                throw DownloadError.storage(desc)
            }
            let streamed = try await sharedSessionManager.fetchBoundedToTempFile(
                request: request, maxBytes: maxBytes, tempFileURL: tempFileURL
            )
            guard let ext = detectValidatedExtension(
                data: streamed.headerBytes, kind: kind, contentType: streamed.contentType, url: streamed.finalURL
            ) else {
                try? FileManager.default.removeItem(at: streamed.tempFileURL)
                throw DownloadError.invalidMagicBytes
            }
            do {
                return try context.store.commitStreamedCachedMedia(
                    tempFileURL: streamed.tempFileURL, sha256Digest: streamed.sha256Digest,
                    byteCount: streamed.byteCount, kind: kind, preferredExtension: ext, remoteURL: url.absoluteString
                )
            } catch {
                try? FileManager.default.removeItem(at: streamed.tempFileURL)
                let host = url.host(percentEncoded: false) ?? "media"
                let desc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)
                logger.warning("Atomic media commit failed for \(host, privacy: .public): \(desc, privacy: .public)")
                throw DownloadError.storage(desc)
            }
        }
    }

    private typealias StreamedDownloadResult = (
        tempFileURL: URL, headerBytes: Data, contentType: String?, finalURL: URL,
        sha256Digest: SHA256.Digest, byteCount: Int64
    )

    @MainActor
    private static func fetchWebKitCookies() async -> [HTTPCookie] { await WKWebsiteDataStore.default().httpCookieStore.allCookies() }

    public static func matchingCookies(for url: URL, from cookies: [HTTPCookie]) -> [HTTPCookie] {
        guard let rawHost = url.host(percentEncoded: false)?.lowercased(), !rawHost.isEmpty else { return [] }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let requestPath = url.path(percentEncoded: false).isEmpty ? "/" : url.path(percentEncoded: false), now = Date()
        return cookies.filter { cookie in
            if cookie.isSecure && !isHTTPS { return false }
            if let expires = cookie.expiresDate, expires <= now { return false }
            var domain = cookie.domain.webLowerTrimmed
            while domain.hasPrefix(".") { domain.removeFirst() }
            guard !domain.isEmpty, rawHost == domain || rawHost.hasSuffix("." + domain) else { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathPrefix = cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/"
            return cookiePath == "/" || requestPath == cookiePath || requestPath.hasPrefix(pathPrefix)
        }
    }

    public static func resolveReferer(from sourceUrl: String) -> String {
        let trimmed = sourceUrl.webTrimmed
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              let host = url.host(percentEncoded: false)?.webLowerTrimmed, !host.isEmpty,
              WebSharedJSON.isKoolearnHost(host) else { return "https://liuxue.koolearn.com/" }
        let portSuffix = url.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        return "https://\(host)\(portSuffix)/"
    }

    private static func normalizedHTTPSURL(from raw: String, sourceUrl: String = "") -> URL? {
        let trimmed = raw.webTrimmed
        guard !trimmed.isEmpty, let candidate = WebSharedJSON.resolveCandidateURLString(trimmed, sourceUrl: sourceUrl),
              var comps = URLComponents(string: candidate) else { return nil }
        comps.fragment = nil
        if var h = comps.host?.webLowerTrimmed { while h.hasSuffix(".") { h.removeLast() }; comps.host = h }
        if let s = comps.scheme?.lowercased() {
            if s == "http", isAllowedHost(comps.host) { comps.scheme = "https"; if comps.port == 80 { comps.port = nil } }
            else { comps.scheme = s }
        }
        if comps.scheme == "https" && comps.port == 443 { comps.port = nil }
        return comps.url
    }

    private final class ResolvedMediaURLCache: Sendable {
        private struct State: Sendable {
            var storage: [String: String] = [:]
            var insertionOrder: [String] = []
            var orderHead = 0
        }
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        func get(key: String) -> String? { state.withLock { $0.storage[key] } }
        @discardableResult
        func set(key: String, value: String) -> Int {
            state.withLock { state in
                if state.storage[key] == nil { state.insertionOrder.append(key) }
                state.storage[key] = value
                var evicted = 0
                while state.storage.count > 512, state.orderHead < state.insertionOrder.count {
                    if state.storage.removeValue(forKey: state.insertionOrder[state.orderHead]) != nil { evicted += 1 }
                    state.orderHead += 1
                }
                if state.orderHead > 128 && state.orderHead * 2 >= state.insertionOrder.count {
                    state.insertionOrder.removeFirst(state.orderHead); state.orderHead = 0
                }
                return evicted
            }
        }
        func remove(key: String) { state.withLock { _ = $0.storage.removeValue(forKey: key) } }
        func clear() { state.withLock { $0.storage.removeAll(keepingCapacity: false); $0.insertionOrder.removeAll(keepingCapacity: false); $0.orderHead = 0 } }
    }

    private final class SharedMediaSessionManager: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private final class TaskState: @unchecked Sendable {
            let tempFileURL: URL
            let maxBytes: Int
            var fileHandle: FileHandle?
            var hasher = SHA256()
            var bytesWritten = 0, cancelled = false, finished = false
            var headerBytes = Data()
            var contentType: String?
            var finalURL: URL?
            var failureError: DownloadError?
            var task: URLSessionDataTask?
            var continuation: CheckedContinuation<StreamedDownloadResult, Error>?
            var isActive: Bool { !cancelled && !finished }
            init(tempFileURL: URL, maxBytes: Int, initialURL: URL?) {
                self.tempFileURL = tempFileURL; self.maxBytes = maxBytes; self.finalURL = initialURL
            }
        }

        private struct ManagerState {
            var states: [Int: TaskState] = [:]
            var sessionStorage: URLSession?
        }

        private let managerState = OSAllocatedUnfairLock<ManagerState>(uncheckedState: ManagerState())

        private func sharedSession() -> URLSession {
            if let existing = managerState.withLockUnchecked({ $0.sessionStorage }) {
                return existing
            }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = KoolearnMediaDownloader.requestTimeoutSeconds
            config.timeoutIntervalForResource = KoolearnMediaDownloader.resourceTimeoutSeconds
            config.waitsForConnectivity = false
            config.httpMaximumConnectionsPerHost = KoolearnMediaDownloader.maxConcurrency
            config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never; config.urlCache = nil
            let queue = OperationQueue()
            queue.name = "com.ieltsworkbench.media.session"; queue.maxConcurrentOperationCount = 1; queue.qualityOfService = .utility
            let created = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            let winner = managerState.withLockUnchecked { manager -> URLSession in
                if let existing = manager.sessionStorage { return existing }
                manager.sessionStorage = created
                return created
            }
            if winner !== created {
                created.invalidateAndCancel()
            }
            return winner
        }

        private func setFailure(_ taskID: Int, _ error: DownloadError, overwrite: Bool = false) {
            managerState.withLockUnchecked { manager in
                if let current = manager.states[taskID], overwrite || current.failureError == nil { current.failureError = error }
            }
        }

        func fetchBoundedToTempFile(request: URLRequest, maxBytes: Int, tempFileURL: URL) async throws -> StreamedDownloadResult {
            let dataTask = sharedSession().dataTask(with: request)
            let taskID = dataTask.taskIdentifier
            let state = TaskState(tempFileURL: tempFileURL, maxBytes: maxBytes, initialURL: request.url)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let alreadyDone = managerState.withLockUnchecked { manager -> Bool in
                        if state.cancelled || state.finished { state.finished = true; return true }
                        state.task = dataTask; state.continuation = continuation; manager.states[taskID] = state; return false
                    }
                    if alreadyDone { continuation.resume(throwing: DownloadError.cancelled) } else { dataTask.resume() }
                }
            } onCancel: {
                let activeTask = managerState.withLockUnchecked { _ -> URLSessionDataTask? in
                    state.cancelled = true
                    if !state.finished && state.failureError == nil { state.failureError = .cancelled }
                    if state.task == nil { state.finished = true }
                    return state.task
                }
                activeTask?.cancel()
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let nextURL = request.url, KoolearnMediaDownloader.isAllowedMediaURL(nextURL) else {
                setFailure(task.taskIdentifier, .hostNotAllowed(request.url?.host(percentEncoded: false) ?? "redirect"), overwrite: true)
                completionHandler(nil); task.cancel(); return
            }
            var sanitized = request
            if let fromHost = response.url?.host(percentEncoded: false)?.lowercased(), let toHost = nextURL.host(percentEncoded: false)?.lowercased(), fromHost != toHost {
                sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            managerState.withLockUnchecked { $0.states[task.taskIdentifier]?.finalURL = nextURL }
            completionHandler(sanitized)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let taskID = dataTask.taskIdentifier
            func fail(_ err: DownloadError) { setFailure(taskID, err); completionHandler(.cancel) }
            guard let (maxBytes, tempFileURL) = managerState.withLockUnchecked({ manager -> (Int, URL)? in
                guard let s = manager.states[taskID], s.isActive else { return nil }
                return (s.maxBytes, s.tempFileURL)
            }) else { return completionHandler(.cancel) }
            guard let http = response as? HTTPURLResponse else { return fail(.network("Non-HTTP response")) }
            if http.statusCode != 200 && http.statusCode != 206 {
                let rawRetry = (http.statusCode == 429 || http.statusCode == 503) ? http.value(forHTTPHeaderField: "Retry-After")?.webTrimmed : nil
                let retryAfter = rawRetry.flatMap(Double.init).flatMap { ($0.isFinite && $0 > 0) ? min($0, 3600) : nil }
                return fail(.httpStatus(http.statusCode, retryAfter: retryAfter))
            }
            if http.expectedContentLength > Int64(maxBytes) { return fail(.payloadTooLarge(maxBytes)) }
            guard FileManager.default.createFile(atPath: tempFileURL.path(percentEncoded: false), contents: nil) else {
                return fail(.storage("Failed to create temporary media file"))
            }
            guard let handle = try? FileHandle(forWritingTo: tempFileURL) else {
                try? FileManager.default.removeItem(at: tempFileURL)
                return fail(.storage("Failed to open temporary media file"))
            }
            let accepted = managerState.withLockUnchecked { manager -> Bool in
                guard let current = manager.states[taskID], current.isActive else { return false }
                current.fileHandle = handle; current.contentType = http.value(forHTTPHeaderField: "Content-Type")
                if let respURL = http.url { current.finalURL = respURL }
                return true
            }
            if !accepted { try? handle.close(); try? FileManager.default.removeItem(at: tempFileURL) }
            completionHandler(accepted ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let taskID = dataTask.taskIdentifier
            let step = managerState.withLockUnchecked { manager -> (cancel: Bool, handle: FileHandle?) in
                guard let state = manager.states[taskID], state.isActive else { return (true, nil) }
                if state.bytesWritten + data.count > state.maxBytes { state.failureError = .payloadTooLarge(state.maxBytes); return (true, nil) }
                if state.headerBytes.count < 64 { state.headerBytes.append(data.prefix(64 - state.headerBytes.count)) }
                state.hasher.update(data: data)
                state.bytesWritten += data.count
                return (false, state.fileHandle)
            }
            if step.cancel { dataTask.cancel() }
            else if let handle = step.handle {
                do { try handle.write(contentsOf: data) }
                catch { setFailure(taskID, .storage(error.localizedDescription)); dataTask.cancel() }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let completed = managerState.withLockUnchecked { manager -> (TaskState, CheckedContinuation<StreamedDownloadResult, Error>?, FileHandle?)? in
                guard let state = manager.states.removeValue(forKey: task.taskIdentifier), !state.finished else { return nil }
                state.finished = true
                let snap = (state, state.continuation, state.fileHandle)
                state.continuation = nil; state.task = nil; state.fileHandle = nil
                return snap
            }
            guard let (state, cont, handle) = completed else { return }
            try? handle?.close()
            let failErr: DownloadError? = state.failureError ?? error.map { err in
                if WebSharedJSON.isURLCancelledError(err) { return .cancelled }
                let ns = err as NSError
                return (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut) ? .timeout : .network(err.localizedDescription)
            } ?? (state.bytesWritten == 0 ? .invalidMagicBytes : nil)
            if let failErr { try? FileManager.default.removeItem(at: state.tempFileURL); cont?.resume(throwing: failErr); return }
            let resolvedURL = state.finalURL ?? task.originalRequest?.url ?? URL(string: "https://koolearn.com")!
            let digest = state.hasher.finalize()
            cont?.resume(returning: (state.tempFileURL, state.headerBytes, state.contentType, resolvedURL, digest, Int64(state.bytesWritten)))
        }
    }
}
