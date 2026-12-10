import AVFoundation
import Foundation
import IELTSData
import OSLog
import WebKit

private extension String {
    var mediaTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Downloads remote Koolearn media into local `AttachmentStore` with single-flight dedup,
/// HTTPS allowlist, streaming byte caps, magic-byte checks, and anti-ban download gating.
public enum KoolearnMediaDownloader {
    private static let requestTimeoutSeconds: TimeInterval = 30
    private static let resourceTimeoutSeconds: TimeInterval = 180
    private static let maxConcurrency: Int = 2
    private static let transientRetryDelayNs: UInt64 = 450_000_000
    private static let allowedHostSuffixes = ["koocdn.com", "koolearn.com", "myqcloud.com"]
    private static let logger = Logger(subsystem: "com.ielts.workbench", category: "KoolearnMediaDownloader")
    private static let singleFlight = SingleFlightMediaCoordinator()
    private static let downloadGate = MediaDownloadGate()
    private static let sharedSessionManager = SharedMediaSessionManager()
    private static let resolvedURLCache = ResolvedMediaURLCache()

    static func clearResolvedURLCache() { resolvedURLCache.clear() }

    public struct MediaCacheOutcome: Sendable {
        public let draft: CaptureDraft
        public let cachedCount: Int
        public let failedCount: Int
        public let diagnosticMessage: String?
        public let durationMs: Double
        public let rejectedHostCount: Int

        public init(
            draft: CaptureDraft, cachedCount: Int, failedCount: Int,
            diagnosticMessage: String?, durationMs: Double = 0, rejectedHostCount: Int = 0
        ) {
            self.draft = draft
            self.cachedCount = cachedCount
            self.failedCount = failedCount
            self.diagnosticMessage = diagnosticMessage
            self.durationMs = max(0, durationMs.isFinite ? durationMs : 0)
            self.rejectedHostCount = max(0, rejectedHostCount)
        }
    }

    private typealias DownloadContext = (referer: String, cookies: [HTTPCookie], store: AttachmentStore)

    // MARK: - Strict Host Allowlist & Magic-Byte Validation

    public static func isAllowedMediaURL(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && isAllowedHost(url.host) }

    private static func isAllowedHost(_ rawHost: String?) -> Bool {
        guard var host = rawHost?.mediaTrimmed.lowercased(), !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        return allowedHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    public static func normalizedDownloadURL(from raw: String, sourceUrl: String = "") -> URL? {
        normalizedHTTPSURL(from: raw, sourceUrl: sourceUrl).flatMap { isAllowedMediaURL($0) ? $0 : nil }
    }

    public static func detectValidatedExtension(
        data: Data, kind: AttachmentKind, contentType: String? = nil, url: URL? = nil
    ) -> String? {
        guard data.count >= 4 else { return nil }
        if let ct = contentType?.mediaTrimmed.lowercased(), !ct.isEmpty {
            let blocked = ["application/json", "application/xml", "application/javascript"]
            if ct.hasPrefix("text/") || blocked.contains(where: { ct.contains($0) }) { return nil }
        }
        let b = [UInt8](data.prefix(16))
        func has(_ off: Int, _ sig: [UInt8]) -> Bool {
            b.count >= off + sig.count && zip(b[off..<(off + sig.count)], sig).allSatisfy(==)
        }
        switch kind {
        case .audio:
            if has(0, [0x49, 0x44, 0x33]) { return "mp3" }
            if has(4, [0x66, 0x74, 0x79, 0x70]) && b.count >= 12 { return "m4a" }
            if has(0, [0x52, 0x49, 0x46, 0x46]) && has(8, [0x57, 0x41, 0x56, 0x45]) { return "wav" }
            if has(0, [0x4F, 0x67, 0x67, 0x53]) { return "ogg" }
            if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 {
                return (((b[1] & 0x06) >> 1) == 0 || url?.pathExtension.lowercased() == "aac") ? "aac" : "mp3"
            }
            return nil
        case .image:
            if has(0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
            if has(0, [0xFF, 0xD8, 0xFF]) { return "jpg" }
            if has(0, [0x47, 0x49, 0x46, 0x38]), b.count >= 6, (b[4] == 0x37 || b[4] == 0x39), b[5] == 0x61 { return "gif" }
            if has(0, [0x52, 0x49, 0x46, 0x46]) && has(8, [0x57, 0x45, 0x42, 0x50]) { return "webp" }
            return nil
        }
    }

    // MARK: - Proactive Active-Page Background Cloning

    static func prefetchMedia(
        urls: [(url: String, kind: AttachmentKind)], sourceUrl: String = "", attachmentStore: AttachmentStore
    ) async {
        guard !urls.isEmpty, !Task.isCancelled else { return }
        var seen = Set<String>()
        let uniqueJobs: [(url: URL, kind: AttachmentKind)] = urls.compactMap { entry in
            guard let url = normalizedDownloadURL(from: entry.url, sourceUrl: sourceUrl),
                  seen.insert("\(entry.kind.rawValue):\(url.absoluteString)").inserted,
                  attachmentStore.cachedRelativePath(forRemoteURL: url.absoluteString) == nil else { return nil }
            return (url, entry.kind)
        }
        guard !uniqueJobs.isEmpty, !(await downloadGate.shouldSkipProactiveBatch()) else { return }
        let cookies = await fetchWebKitCookies()
        guard !Task.isCancelled else { return }
        let ctx: DownloadContext = (resolveReferer(from: sourceUrl), cookies, attachmentStore)
        for job in uniqueJobs where !Task.isCancelled && attachmentStore.cachedRelativePath(forRemoteURL: job.url.absoluteString) == nil {
            do { _ = try await resolveOrDownloadSingle(url: job.url, kind: job.kind, context: ctx, mode: .proactivePrefetch) }
            catch is CancellationError { return }
            catch {
                let kindRaw = job.kind.rawValue
                logger.debug("Proactive clone skipped (\(kindRaw, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                switch error as? DownloadError {
                case .proactivePaused, .proactiveBudgetExhausted, .cancelled: return
                case .httpStatus(let code, _) where code == 429 || code == 401: return
                default: continue
                }
            }
        }
    }

    static func prefetchMediaFromDraft(_ draft: CaptureDraft, attachmentStore: AttachmentStore) async {
        var items: [(url: String, kind: AttachmentKind)] = []
        func add(_ raw: String, _ kind: AttachmentKind) { if !raw.mediaTrimmed.isEmpty { items.append((raw, kind)) } }
        let sourceUrl: String
        switch draft {
        case .objectiveTest(let obj):
            sourceUrl = obj.sourceUrl
            for mat in obj.materials {
                if obj.skill == .listening { add(mat.audioUrl, .audio) }
                for grp in mat.questionGroups { (grp.imageUrls ?? []).forEach { add($0, .image) } }
            }
        case .writing(let w):
            sourceUrl = w.sourceUrl
            ([w.imageUrl] + w.extraImageUrls).forEach { add($0, .image) }
        case .speaking(let s):
            sourceUrl = s.sourceUrl
            s.questions.forEach { q in
                add(q.questionAudioUrl, .audio)
                add(q.userAudioUrl, .audio)
            }
        case .snapshot: return
        }
        await prefetchMedia(urls: items, sourceUrl: sourceUrl, attachmentStore: attachmentStore)
    }

    // MARK: - Save-Time Caching Entry Point

    private typealias SpeakingDraftQ = CapturedSpeakingQuestionDraft

    private enum SpeakingAudioSlot: CaseIterable {
        case prompt, user
        var role: String { self == .user ? "user" : "prompt" }
        var url: KeyPath<SpeakingDraftQ, String> { self == .user ? \.userAudioUrl : \.questionAudioUrl }
        var local: WritableKeyPath<SpeakingDraftQ, String> { self == .user ? \.userAudioLocalPath : \.questionAudioLocalPath }
        var duration: WritableKeyPath<SpeakingDraftQ, Double?> { self == .user ? \.userAudioDurationSec : \.questionAudioDurationSec }
    }

    private struct CacheCounts {
        var cached = 0
        var failed = 0
        var rejected = 0
        mutating func add(_ stats: (cached: Int, failed: Int)) {
            cached += stats.cached
            failed += stats.failed
        }
    }

    private static func isExistingLocalPath(_ path: String, in store: AttachmentStore, allowAbsoluteFile: Bool = false) -> Bool {
        guard !path.isEmpty else { return false }
        let lower = path.lowercased()
        if allowAbsoluteFile && (lower.hasPrefix("http://") || lower.hasPrefix("https://")) { return false }
        return store.existingFileURL(forRelativePath: path) != nil || (allowAbsoluteFile && FileManager.default.fileExists(atPath: path))
    }

    public static func cacheMediaIfNeeded(for draft: CaptureDraft, attachmentStore: AttachmentStore) async -> MediaCacheOutcome {
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        var counts = CacheCounts()

        func makeOutcome(_ d: CaptureDraft, diag: String? = nil) -> MediaCacheOutcome {
            MediaCacheOutcome(
                draft: d, cachedCount: counts.cached, failedCount: counts.failed, diagnosticMessage: diag,
                durationMs: Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0,
                rejectedHostCount: counts.rejected
            )
        }

        @discardableResult
        func enqueueSlot<Tag>(
            existing: String, remote: String, sourceUrl: String, kind: AttachmentKind, tag: Tag,
            allowAbsoluteFile: Bool = false, rejectNotice: String, jobs: inout [BatchJob<Tag>],
            onCacheHit: (String) -> Void
        ) -> String? {
            let local = existing.mediaTrimmed
            if isExistingLocalPath(local, in: attachmentStore, allowAbsoluteFile: allowAbsoluteFile) { return local }
            let trimmedRemote = remote.mediaTrimmed
            guard !trimmedRemote.isEmpty else { return nil }
            guard let url = normalizedDownloadURL(from: trimmedRemote, sourceUrl: sourceUrl) else {
                counts.rejected += 1
                logger.notice("\(rejectNotice, privacy: .public)")
                return nil
            }
            if let cached = attachmentStore.cachedRelativePath(forRemoteURL: url.absoluteString) {
                onCacheHit(cached)
                counts.cached += 1
                return cached
            }
            jobs.append((tag, url, kind))
            return nil
        }

        func runBatch<Tag: Sendable>(
            _ jobs: [BatchJob<Tag>], sourceUrl: String,
            onSuccess: (Tag, String) async -> Void, onFailure: (Tag, DownloadError) -> String
        ) async -> (cached: Int, failed: Int) {
            guard !jobs.isEmpty else { return (0, 0) }
            var seenKeys = Set<String>()
            let uniqueJobs: [(key: String, url: URL, kind: AttachmentKind)] = jobs.compactMap { job in
                let key = "\(job.kind.rawValue):\(job.url.absoluteString)"
                return seenKeys.insert(key).inserted ? (key, job.url, job.kind) : nil
            }
            let results = await downloadUnique(uniqueJobs, sourceUrl: sourceUrl, attachmentStore: attachmentStore)
            var batchCached = 0
            var batchFailed = 0
            for job in jobs {
                let key = "\(job.kind.rawValue):\(job.url.absoluteString)"
                switch results[key] ?? .failure(.cancelled) {
                case .success(let path):
                    await onSuccess(job.tag, path)
                    batchCached += 1
                case .failure(let err):
                    batchFailed += 1
                    let msg = onFailure(job.tag, err)
                    logger.notice("\(msg, privacy: .public)")
                }
            }
            return (batchCached, batchFailed)
        }

        switch draft {
        case .objectiveTest(var objective):
            struct GroupKey: Hashable, Sendable {
                let materialIdx: Int
                let groupIdx: Int
            }
            enum ObjJobTag: Sendable { case audio(Int), groupImage(GroupKey, Int) }
            var audioFailures = 0
            var imageFailures = 0
            var batchJobs: [BatchJob<ObjJobTag>] = []

            func compactedLocalPaths(slots: [String?], fallback: [String]) -> [String]? {
                var seen = Set<String>()
                let result = (slots.compactMap { $0?.mediaTrimmed } + fallback).filter { !$0.isEmpty && seen.insert($0).inserted }
                return result.isEmpty ? nil : result
            }

            if objective.skill == .listening {
                for idx in objective.materials.indices {
                    let part = objective.materials[idx].part
                    enqueueSlot(
                        existing: objective.materials[idx].audioLocalPath, remote: objective.materials[idx].audioUrl,
                        sourceUrl: objective.sourceUrl, kind: .audio, tag: .audio(idx),
                        rejectNotice: "Audio URL rejected by media host allowlist for part \(part)", jobs: &batchJobs
                    ) { objective.materials[idx].audioLocalPath = $0 }
                }
            }

            var groupStates: [GroupKey: (slots: [String?], fallback: [String])] = [:]
            for matIdx in objective.materials.indices {
                for grpIdx in objective.materials[matIdx].questionGroups.indices {
                    let grp = objective.materials[matIdx].questionGroups[grpIdx]
                    let urls = grp.imageUrls ?? []
                    guard !urls.isEmpty else { continue }
                    let key = GroupKey(materialIdx: matIdx, groupIdx: grpIdx)
                    let rawExisting = grp.imageLocalPaths ?? []
                    var seenExisting = Set<String>()
                    let existingValid = rawExisting.map(\.mediaTrimmed).filter {
                        isExistingLocalPath($0, in: attachmentStore) && seenExisting.insert($0).inserted
                    }
                    var slots = Array<String?>(repeating: nil, count: urls.count)
                    for (urlIdx, rawImg) in urls.enumerated() {
                        let trimmedImg = rawImg.mediaTrimmed
                        guard !trimmedImg.isEmpty else { continue }
                        let posCandidate = rawExisting.count == urls.count ? rawExisting[urlIdx].mediaTrimmed : ""
                        let positionalLocal = isExistingLocalPath(posCandidate, in: attachmentStore) ? posCandidate : nil
                        guard let url = normalizedDownloadURL(from: trimmedImg, sourceUrl: objective.sourceUrl) else {
                            if let positionalLocal { slots[urlIdx] = positionalLocal }
                            else {
                                counts.rejected += 1
                                logger.notice("Question group image URL rejected by media host allowlist")
                            }
                            continue
                        }
                        if let cached = attachmentStore.cachedRelativePath(forRemoteURL: url.absoluteString) {
                            slots[urlIdx] = cached
                            if !seenExisting.contains(cached) { counts.cached += 1 }
                        } else if let positionalLocal { slots[urlIdx] = positionalLocal }
                        else { batchJobs.append((.groupImage(key, urlIdx), url, .image)) }
                    }
                    groupStates[key] = (slots, existingValid)
                }
            }

            counts.add(await runBatch(batchJobs, sourceUrl: objective.sourceUrl, onSuccess: { tag, path in
                switch tag {
                case .audio(let idx): objective.materials[idx].audioLocalPath = path
                case .groupImage(let key, let urlIdx):
                    if let n = groupStates[key]?.slots.count, urlIdx < n { groupStates[key]?.slots[urlIdx] = path }
                }
            }, onFailure: { tag, err in
                switch tag {
                case .audio(let idx):
                    audioFailures += 1
                    return "Audio cache skipped for part \(objective.materials[idx].part): \(err.localizedDescription)"
                case .groupImage:
                    imageFailures += 1
                    return "Question group image cache skipped: \(err.localizedDescription)"
                }
            }))
            for (key, state) in groupStates {
                objective.materials[key.materialIdx].questionGroups[key.groupIdx].imageLocalPaths =
                    compactedLocalPaths(slots: state.slots, fallback: state.fallback)
            }
            let diag: String? = counts.failed == 0 ? nil
                : audioFailures > 0 && imageFailures > 0
                    ? "部分听力音频与配图未能本地缓存（共 \(counts.failed) 份），作答记录已完整保留。"
                    : audioFailures > 0
                        ? "部分听力音频未能本地缓存（\(audioFailures) 份），作答记录已完整保留。"
                        : "部分题目配图未能本地缓存（\(imageFailures) 份），作答记录已完整保留。"
            return makeOutcome(.objectiveTest(objective), diag: diag)

        case .writing(var writing):
            var jobs: [BatchJob<Int>] = []
            let existingPrimary = writing.imagePath.mediaTrimmed
            let rawPrimary = writing.imageUrl.mediaTrimmed
            let lowPrimary = existingPrimary.lowercased()
            let remotePrimary = !rawPrimary.isEmpty ? rawPrimary
                : ((lowPrimary.hasPrefix("http://") || lowPrimary.hasPrefix("https://")) ? existingPrimary : "")
            enqueueSlot(
                existing: existingPrimary, remote: remotePrimary, sourceUrl: writing.sourceUrl, kind: .image, tag: 0,
                allowAbsoluteFile: true, rejectNotice: "Writing primary image URL rejected by media host allowlist", jobs: &jobs
            ) { writing.imagePath = $0 }
            let missing = writing.extraImageUrls.count - writing.extraImagePaths.count
            if missing > 0 { writing.extraImagePaths.append(contentsOf: Array(repeating: "", count: missing)) }
            for (extraIdx, rawExtra) in writing.extraImageUrls.enumerated() {
                enqueueSlot(
                    existing: writing.extraImagePaths[extraIdx], remote: rawExtra, sourceUrl: writing.sourceUrl,
                    kind: .image, tag: extraIdx + 1, allowAbsoluteFile: true,
                    rejectNotice: "Writing extra image URL rejected by media host allowlist", jobs: &jobs
                ) { writing.extraImagePaths[extraIdx] = $0 }
            }
            counts.add(await runBatch(jobs, sourceUrl: writing.sourceUrl, onSuccess: { tag, path in
                if tag == 0 { writing.imagePath = path }
                else if tag - 1 < writing.extraImagePaths.count { writing.extraImagePaths[tag - 1] = path }
            }, onFailure: { _, err in "Writing chart cache skipped: \(err.localizedDescription)" }))
            return makeOutcome(
                .writing(writing),
                diag: counts.failed == 0 ? nil : "写作图表未能本地缓存（\(counts.failed) 份），作文原文已完整保留。"
            )

        case .speaking(var speaking):
            var jobs: [BatchJob<(Int, SpeakingAudioSlot)>] = []
            func probeDurationIfNeeded(idx: Int, slot: SpeakingAudioSlot, path: String) async {
                guard speaking.questions[idx][keyPath: slot.duration] == nil else { return }
                speaking.questions[idx][keyPath: slot.duration] =
                    await probeLocalAudioDurationSeconds(relativePath: path, attachmentStore: attachmentStore)
            }
            for idx in speaking.questions.indices {
                for slot in SpeakingAudioSlot.allCases {
                    if let localPath = enqueueSlot(
                        existing: speaking.questions[idx][keyPath: slot.local], remote: speaking.questions[idx][keyPath: slot.url],
                        sourceUrl: speaking.sourceUrl, kind: .audio, tag: (idx, slot),
                        rejectNotice: "Speaking \(slot.role) audio URL rejected by media host allowlist", jobs: &jobs,
                        onCacheHit: { speaking.questions[idx][keyPath: slot.local] = $0 }
                    ) { await probeDurationIfNeeded(idx: idx, slot: slot, path: localPath) }
                }
            }
            counts.add(await runBatch(jobs, sourceUrl: speaking.sourceUrl, onSuccess: { tag, path in
                speaking.questions[tag.0][keyPath: tag.1.local] = path
                await probeDurationIfNeeded(idx: tag.0, slot: tag.1, path: path)
            }, onFailure: { tag, err in "Speaking \(tag.1.role) audio skipped: \(err.localizedDescription)" }))
            return makeOutcome(
                .speaking(speaking),
                diag: counts.failed == 0 ? nil : "部分口语音频未能本地缓存（\(counts.failed) 份），作答记录已完整保留。"
            )

        case .snapshot:
            return makeOutcome(draft)
        }
    }

    // MARK: - Reference-Counted Single-Flight & Anti-Ban Global Download Gate

    private static func probeLocalAudioDurationSeconds(relativePath: String, attachmentStore: AttachmentStore) async -> Double? {
        let trimmed = relativePath.mediaTrimmed
        guard !trimmed.isEmpty, let fileURL = attachmentStore.existingFileURL(forRelativePath: trimmed),
              let cmDuration = try? await AVURLAsset(url: fileURL).load(.duration) else { return nil }
        let sec = CMTimeGetSeconds(cmDuration)
        return (sec.isFinite && sec > 0 && sec < 86_400) ? ((sec * 100).rounded() / 100) : nil
    }

    private enum DownloadMode: Sendable { case proactivePrefetch, userSave }

    private final class CancellableWaiter<Output: Sendable>: @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private var cancelled = false
        private var resumed = false
        private var continuation: CheckedContinuation<Output, Error>?

        func attach(_ continuation: CheckedContinuation<Output, Error>) -> Bool {
            lock.withLock {
                if cancelled {
                    resumed = true
                    return false
                }
                self.continuation = continuation
                return true
            }
        }

        func markCancelled() -> Bool {
            lock.withLock {
                cancelled = true
                return !resumed
            }
        }

        func claim(onlyIfActive: Bool = false) -> CheckedContinuation<Output, Error>? {
            lock.withLock {
                guard !resumed, (!onlyIfActive || !cancelled) else { return nil }
                resumed = true
                let c = continuation
                continuation = nil
                return c
            }
        }

        func finish(with result: Result<Output, Error>) { claim()?.resume(with: result) }
    }

    private struct FlightFailure: Error, Sendable {
        let underlying: DownloadError
        let executedMode: DownloadMode
    }

    private actor SingleFlightMediaCoordinator {
        private final class Flight {
            let id = UUID()
            var waiters: [UUID: CancellableWaiter<String>] = [:]
            var task: Task<Void, Never>?
        }
        private var flights: [String: Flight] = [:]

        func run(key: String, mode: DownloadMode, operation: @escaping @Sendable () async throws -> String) async throws -> String {
            if Task.isCancelled { throw DownloadError.cancelled }
            let waiter = CancellableWaiter<String>()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    guard waiter.attach(cont) else { return cont.resume(throwing: DownloadError.cancelled) }
                    if let existing = flights[key] { return existing.waiters[waiter.id] = waiter }
                    let flight = Flight()
                    flight.waiters[waiter.id] = waiter
                    flights[key] = flight
                    let flightId = flight.id
                    flight.task = Task { [weak self] in
                        let result: Result<String, Error>
                        do { result = .success(try await operation()) }
                        catch is CancellationError { result = .failure(FlightFailure(underlying: .cancelled, executedMode: mode)) }
                        catch let err as DownloadError { result = .failure(FlightFailure(underlying: err, executedMode: mode)) }
                        catch { result = .failure(FlightFailure(underlying: .network(error.localizedDescription), executedMode: mode)) }
                        await self?.completeFlight(key: key, flightId: flightId, result: result)
                    }
                }
            } onCancel: {
                if waiter.markCancelled() { Task(priority: .utility) { await self.cancelWaiter(key: key, waiterId: waiter.id) } }
            }
        }

        private func cancelWaiter(key: String, waiterId: UUID) {
            guard let flight = flights[key], let removed = flight.waiters.removeValue(forKey: waiterId) else { return }
            removed.finish(with: .failure(DownloadError.cancelled))
            if flight.waiters.isEmpty {
                flights.removeValue(forKey: key)
                flight.task?.cancel()
            }
        }

        private func completeFlight(key: String, flightId: UUID, result: Result<String, Error>) {
            guard let flight = flights[key], flight.id == flightId else { return }
            flights.removeValue(forKey: key)
            flight.waiters.values.forEach { $0.finish(with: result) }
            flight.waiters.removeAll()
        }
    }

    private actor MediaDownloadGate {
        private var activeProactiveCount = 0
        private var activeSaveCount = 0
        private var consecutiveForbiddenCount = 0
        private var saveWaiters: [CancellableWaiter<Void>] = []
        private var proactiveWaiters: [CancellableWaiter<Void>] = []
        private var proactiveCooldownUntil: Date = .distantPast
        private var lastProactiveFinishedAt: Date = .distantPast
        private var recentProactiveTimestamps: [Date] = []

        func shouldSkipProactiveBatch() -> Bool { proactiveRejectionError(now: Date()) != nil }

        func withGate<T: Sendable>(mode: DownloadMode, operation: @escaping @Sendable () async throws -> T) async throws -> T {
            try await acquire(mode: mode)
            do {
                if mode == .proactivePrefetch {
                    if lastProactiveFinishedAt != .distantPast {
                        let rem = Double.random(in: 0.5...0.9) - Date().timeIntervalSince(lastProactiveFinishedAt)
                        if rem > 0 { try await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000)) }
                    }
                    if Task.isCancelled { throw DownloadError.cancelled }
                    let now = Date()
                    if let rejection = proactiveRejectionError(now: now) { throw rejection }
                    recentProactiveTimestamps.append(now)
                }
                let value = try await operation()
                release(mode: mode, succeeded: true)
                return value
            } catch {
                release(mode: mode, succeeded: false, error: error as? DownloadError)
                throw error is CancellationError ? DownloadError.cancelled : error
            }
        }

        private func canAcquireImmediately(mode: DownloadMode, now: Date) throws -> Bool {
            if mode == .proactivePrefetch {
                if let rejection = proactiveRejectionError(now: now) { throw rejection }
                return activeProactiveCount < 1 && activeSaveCount == 0 && saveWaiters.isEmpty
            }
            return (activeSaveCount + activeProactiveCount) < 2
        }

        private func grantOrCancel(_ waiter: CancellableWaiter<Void>, onGrant: () -> Void) {
            if let activeCont = waiter.claim(onlyIfActive: true) {
                onGrant()
                activeCont.resume()
            } else {
                waiter.finish(with: .failure(DownloadError.cancelled))
            }
        }

        private func acquire(mode: DownloadMode) async throws {
            if Task.isCancelled { throw DownloadError.cancelled }
            if try canAcquireImmediately(mode: mode, now: Date()) {
                if mode == .proactivePrefetch { activeProactiveCount += 1 } else { activeSaveCount += 1 }
                return
            }
            let waiter = CancellableWaiter<Void>()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    guard waiter.attach(cont) else { return cont.resume(throwing: DownloadError.cancelled) }
                    do {
                        if try canAcquireImmediately(mode: mode, now: Date()) {
                            return grantOrCancel(waiter) {
                                if mode == .proactivePrefetch { activeProactiveCount += 1 } else { activeSaveCount += 1 }
                            }
                        }
                    } catch { return waiter.finish(with: .failure(error)) }
                    if mode == .proactivePrefetch { proactiveWaiters.append(waiter) } else { saveWaiters.append(waiter) }
                }
            } onCancel: {
                if waiter.markCancelled() { Task(priority: .utility) { await self.cancelWaiter(id: waiter.id, mode: mode) } }
            }
        }

        private func cancelWaiter(id: UUID, mode: DownloadMode) {
            func remove(from list: inout [CancellableWaiter<Void>]) {
                if let idx = list.firstIndex(where: { $0.id == id }) {
                    list.remove(at: idx).finish(with: .failure(DownloadError.cancelled))
                }
            }
            if mode == .proactivePrefetch { remove(from: &proactiveWaiters) } else { remove(from: &saveWaiters) }
        }

        private func applyCooldown(seconds: TimeInterval, now: Date) {
            proactiveCooldownUntil = max(proactiveCooldownUntil, now.addingTimeInterval(seconds))
            abortProactiveWaiters(with: .proactivePaused)
        }

        private func release(mode: DownloadMode, succeeded: Bool, error: DownloadError? = nil) {
            let now = Date()
            if mode == .proactivePrefetch {
                activeProactiveCount = max(0, activeProactiveCount - 1)
                lastProactiveFinishedAt = now
            } else {
                activeSaveCount = max(0, activeSaveCount - 1)
            }
            if succeeded {
                consecutiveForbiddenCount = 0
            } else if case .httpStatus(let code, let retryAfter) = error {
                if code == 429 { applyCooldown(seconds: max(15 * 60, retryAfter ?? 0), now: now) }
                else if code == 401 { applyCooldown(seconds: 5 * 60, now: now) }
                else if code == 403 {
                    consecutiveForbiddenCount += 1
                    if consecutiveForbiddenCount >= 2 { applyCooldown(seconds: 5 * 60, now: now) }
                }
            }
            drainWaiters(now: now)
        }

        private func drainWaiters(now: Date) {
            func wake(from list: inout [CancellableWaiter<Void>], active: inout Int, canWake: (Int) -> Bool) {
                while canWake(active) && !list.isEmpty { grantOrCancel(list.removeFirst()) { active += 1 } }
            }
            let proactive = activeProactiveCount
            wake(from: &saveWaiters, active: &activeSaveCount) { ($0 + proactive) < 2 }
            if let rejection = proactiveRejectionError(now: now) { return abortProactiveWaiters(with: rejection) }
            let save = activeSaveCount
            let noSaveWaiters = saveWaiters.isEmpty
            wake(from: &proactiveWaiters, active: &activeProactiveCount) { save == 0 && noSaveWaiters && $0 < 1 }
        }

        private func abortProactiveWaiters(with error: DownloadError) {
            let pending = proactiveWaiters
            proactiveWaiters.removeAll()
            pending.forEach { $0.finish(with: .failure(error)) }
        }

        private func proactiveRejectionError(now: Date) -> DownloadError? {
            if now < proactiveCooldownUntil { return .proactivePaused }
            recentProactiveTimestamps.removeAll { now.timeIntervalSince($0) > 300 }
            return recentProactiveTimestamps.count >= 15 ? .proactiveBudgetExhausted : nil
        }
    }

    // MARK: - Unified Batch Runner, Retry & Single-Flight Upgrade

    private typealias BatchJob<Tag: Sendable> = (tag: Tag, url: URL, kind: AttachmentKind)

    private enum DownloadError: Error, LocalizedError, Sendable {
        case hostNotAllowed(String), httpStatus(Int, retryAfter: TimeInterval?), payloadTooLarge(Int)
        case invalidMagicBytes, cancelled, proactivePaused, proactiveBudgetExhausted
        case network(String), storage(String)

        var isTransientRetryable: Bool {
            if case .network = self { return true }
            if case .httpStatus(let code, _) = self { return (500...599).contains(code) }
            return false
        }

        var isUpgradeableFromProactive: Bool {
            switch self {
            case .proactivePaused, .proactiveBudgetExhausted, .cancelled: return true
            default: return isTransientRetryable
            }
        }

        var errorDescription: String? {
            switch self {
            case .hostNotAllowed(let host): return "Disallowed media host: \(host)"
            case .httpStatus(let code, _): return "Unexpected HTTP status \(code)"
            case .payloadTooLarge(let limit): return "Media exceeded safety cap (\(limit) bytes)"
            case .invalidMagicBytes: return "Media payload failed magic-byte validation"
            case .cancelled: return "Download cancelled"
            case .proactivePaused: return "Proactive media cloning paused during anti-ban cooldown"
            case .proactiveBudgetExhausted: return "Proactive media cloning budget reached for current window"
            case .network(let message): return "Network error: \(message)"
            case .storage(let message): return "Attachment store error: \(message)"
            }
        }
    }

    private static func downloadUnique(
        _ uniqueJobs: [(key: String, url: URL, kind: AttachmentKind)],
        sourceUrl: String, attachmentStore: AttachmentStore
    ) async -> [String: Result<String, DownloadError>] {
        let ctx: DownloadContext = (resolveReferer(from: sourceUrl), await fetchWebKitCookies(), attachmentStore)
        var resultByKey: [String: Result<String, DownloadError>] = [:]
        await withTaskGroup(of: (String, Result<String, DownloadError>).self) { group in
            var nextIdx = 0
            func enqueueNext() {
                let item = uniqueJobs[nextIdx]
                nextIdx += 1
                group.addTask {
                    do {
                        return (item.key, .success(try await resolveOrDownloadSingle(
                            url: item.url, kind: item.kind, context: ctx, mode: .userSave
                        )))
                    } catch let err as DownloadError { return (item.key, .failure(err)) }
                    catch { return (item.key, .failure(.network(error.localizedDescription))) }
                }
            }
            while nextIdx < min(maxConcurrency, uniqueJobs.count) { enqueueNext() }
            while let (key, res) = await group.next() {
                resultByKey[key] = res
                if nextIdx < uniqueJobs.count && !Task.isCancelled { enqueueNext() }
            }
        }
        return resultByKey
    }

    private static func runSingleFlightWithModeUpgrade(
        coordinator: SingleFlightMediaCoordinator, key: String, mode: DownloadMode,
        retryDelayNanoseconds: UInt64 = transientRetryDelayNs,
        performAttempt: @escaping @Sendable (_ effectiveMode: DownloadMode, _ initialAttempt: Int) async throws -> String
    ) async throws -> String {
        do {
            return try await coordinator.run(key: key, mode: mode) { try await performAttempt(mode, 0) }
        } catch let flightFailure as FlightFailure {
            let err = flightFailure.underlying
            if mode == .userSave, flightFailure.executedMode == .proactivePrefetch,
               err.isUpgradeableFromProactive, !Task.isCancelled {
                if err.isTransientRetryable && retryDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                    if Task.isCancelled { throw DownloadError.cancelled }
                }
                return try await performAttempt(.userSave, err.isTransientRetryable ? 1 : 0)
            }
            throw err
        }
    }

    public static func verifySingleFlightUserSaveCoalescedRetry() async -> (
        proactiveFailed: Bool, userSaveSucceeded: Bool, userSaveResult: String, totalAttempts: Int
    ) {
        let localCoordinator = SingleFlightMediaCoordinator()
        let key = "verify-singleflight-\(UUID().uuidString)"
        actor Counter {
            var value = 0
            func next() -> Int {
                value += 1
                return value
            }
        }
        let counter = Counter()
        @Sendable func invoke(_ mode: DownloadMode) async throws -> String {
            try await runSingleFlightWithModeUpgrade(
                coordinator: localCoordinator, key: key, mode: mode, retryDelayNanoseconds: 5_000_000
            ) { effectiveMode, initialAttempt in
                var attempt = initialAttempt
                while await counter.next() == 1 {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    let err = DownloadError.httpStatus(503, retryAfter: nil)
                    if effectiveMode == .userSave && attempt < 1 && err.isTransientRetryable {
                        attempt += 1
                        continue
                    }
                    throw err
                }
                return "attachments/audio/coalesced_retry_ok.ogg"
            }
        }
        async let proactiveOutcome: Bool = (try? await invoke(.proactivePrefetch)) == nil
        try? await Task.sleep(nanoseconds: 15_000_000)
        do {
            let saved = try await invoke(.userSave)
            return (await proactiveOutcome, true, saved, await counter.value)
        } catch {
            return (await proactiveOutcome, false, error.localizedDescription, await counter.value)
        }
    }

    private static func resolveOrDownloadSingle(
        url: URL, kind: AttachmentKind, context: DownloadContext, mode: DownloadMode
    ) async throws -> String {
        guard isAllowedMediaURL(url) else { throw DownloadError.hostNotAllowed(url.host ?? url.absoluteString) }
        let flightKey = "\(context.store.attachmentsDirectoryURL.path)|\(url.absoluteString)"
        if let memoized = resolvedURLCache.get(key: flightKey) {
            if context.store.existingFileURL(forRelativePath: memoized) != nil { return memoized }
            resolvedURLCache.remove(key: flightKey)
        }
        if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) {
            resolvedURLCache.set(key: flightKey, value: existing)
            return existing
        }
        let resolved = try await runSingleFlightWithModeUpgrade(coordinator: singleFlight, key: flightKey, mode: mode) {
            effectiveMode, initialAttempt in
            if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) { return existing }
            return try await downloadGate.withGate(mode: effectiveMode) {
                if let existing = context.store.cachedRelativePath(forRemoteURL: url.absoluteString) { return existing }
                return try await downloadAndStore(
                    url: url, kind: kind, context: context, mode: effectiveMode, initialAttempt: initialAttempt
                )
            }
        }
        resolvedURLCache.set(key: flightKey, value: resolved)
        return resolved
    }

    private static func downloadAndStore(
        url: URL, kind: AttachmentKind, context: DownloadContext, mode: DownloadMode, initialAttempt: Int = 0
    ) async throws -> String {
        var attempt = initialAttempt
        while true {
            do {
                guard isAllowedMediaURL(url) else { throw DownloadError.hostNotAllowed(url.host ?? url.absoluteString) }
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
                let matched = matchingCookies(for: url, from: context.cookies)
                if !matched.isEmpty,
                   let cookieHeader = HTTPCookie.requestHeaderFields(with: matched)["Cookie"], !cookieHeader.isEmpty {
                    request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                }
                let maxBytes = kind == .audio ? (60 * 1024 * 1024) : (10 * 1024 * 1024)
                let streamed = try await sharedSessionManager.fetchBoundedToTempFile(request: request, maxBytes: maxBytes)
                defer { try? FileManager.default.removeItem(at: streamed.tempFileURL) }
                guard let ext = detectValidatedExtension(
                    data: streamed.headerBytes, kind: kind, contentType: streamed.contentType, url: streamed.finalURL
                ) else { throw DownloadError.invalidMagicBytes }
                do {
                    return try context.store.saveAndRecordCachedMedia(
                        fromFileURL: streamed.tempFileURL, kind: kind, preferredExtension: ext, remoteURL: url.absoluteString
                    )
                } catch {
                    let host = url.host ?? "media"
                    let desc = error.localizedDescription
                    logger.warning("Atomic media save failed for \(host, privacy: .public): \(desc, privacy: .public)")
                    throw DownloadError.storage(desc)
                }
            } catch let err as DownloadError {
                guard mode == .userSave && attempt < 1 && err.isTransientRetryable && !Task.isCancelled else { throw err }
                attempt += 1
                try? await Task.sleep(nanoseconds: transientRetryDelayNs)
                if Task.isCancelled { throw DownloadError.cancelled }
            }
        }
    }

    private typealias StreamedDownloadResult = (tempFileURL: URL, headerBytes: Data, contentType: String?, finalURL: URL)

    // MARK: - Cookie, Referer, URL & Bounded Cache Helpers

    @MainActor
    private static func fetchWebKitCookies() async -> [HTTPCookie] {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies()
    }

    private static func matchingCookies(for url: URL, from cookies: [HTTPCookie]) -> [HTTPCookie] {
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return [] }
        let requestPath = url.path.isEmpty ? "/" : url.path
        let now = Date()
        return cookies.filter { cookie in
            if let expires = cookie.expiresDate, expires <= now { return false }
            var domain = cookie.domain.mediaTrimmed.lowercased()
            while domain.hasPrefix(".") { domain.removeFirst() }
            guard !domain.isEmpty, rawHost == domain || rawHost.hasSuffix("." + domain) else { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathPrefix = cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/"
            return cookiePath == "/" || requestPath == cookiePath || requestPath.hasPrefix(pathPrefix)
        }
    }

    private static func resolveReferer(from sourceUrl: String) -> String {
        let trimmed = sourceUrl.mediaTrimmed
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), host == "koolearn.com" || host.hasSuffix(".koolearn.com")
        else { return "https://liuxue.koolearn.com/" }
        return url.absoluteString
    }

    private static func normalizedHTTPSURL(from raw: String, sourceUrl: String = "") -> URL? {
        let trimmed = raw.mediaTrimmed
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if trimmed.hasPrefix("//") { candidate = "https:\(trimmed)" }
        else if trimmed.hasPrefix("/") {
            let origin = WebSharedJSON.resolvedKoolearnOriginURL(from: sourceUrl)
            guard let resolved = URL(string: trimmed, relativeTo: origin)?.absoluteURL else { return nil }
            candidate = resolved.absoluteString
        } else { candidate = trimmed }
        guard var comps = URLComponents(string: candidate) else { return nil }
        if comps.scheme?.lowercased() == "http", isAllowedHost(comps.host) { comps.scheme = "https" }
        return comps.url
    }

    private final class ResolvedMediaURLCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: String] = [:]
        private var insertionOrder: [String] = []

        func get(key: String) -> String? { lock.withLock { storage[key] } }
        func set(key: String, value: String) {
            lock.withLock {
                if storage[key] == nil { insertionOrder.append(key) }
                storage[key] = value
                while storage.count > 512, !insertionOrder.isEmpty { storage.removeValue(forKey: insertionOrder.removeFirst()) }
            }
        }
        func remove(key: String) {
            lock.withLock { if storage.removeValue(forKey: key) != nil { insertionOrder.removeAll { $0 == key } } }
        }
        func clear() {
            lock.withLock {
                storage.removeAll(keepingCapacity: false)
                insertionOrder.removeAll(keepingCapacity: false)
            }
        }
    }

    // MARK: - Shared Ephemeral URLSession & Streaming Router

    private final class SharedMediaSessionManager: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private final class TaskState: @unchecked Sendable {
            let tempFileURL: URL
            let maxBytes: Int
            var fileHandle: FileHandle?
            var bytesWritten = 0
            var headerBytes = Data()
            var contentType: String?
            var finalURL: URL?
            var failureError: DownloadError?
            var task: URLSessionDataTask?
            var continuation: CheckedContinuation<StreamedDownloadResult, Error>?
            var cancelled = false
            var finished = false
            init(tempFileURL: URL, maxBytes: Int, initialURL: URL?) {
                self.tempFileURL = tempFileURL
                self.maxBytes = maxBytes
                self.finalURL = initialURL
            }
        }

        private let lock = NSLock()
        private var states: [Int: TaskState] = [:]
        private var sessionStorage: URLSession?

        private func sharedSession() -> URLSession {
            lock.withLock {
                if let existing = sessionStorage { return existing }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = KoolearnMediaDownloader.requestTimeoutSeconds
                config.timeoutIntervalForResource = KoolearnMediaDownloader.resourceTimeoutSeconds
                config.waitsForConnectivity = false
                config.httpMaximumConnectionsPerHost = KoolearnMediaDownloader.maxConcurrency
                config.httpShouldSetCookies = false
                config.httpCookieAcceptPolicy = .never
                config.urlCache = nil
                let queue = OperationQueue()
                queue.name = "com.ieltsworkbench.media.session"
                queue.maxConcurrentOperationCount = 1
                queue.qualityOfService = .utility
                let created = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                sessionStorage = created
                return created
            }
        }

        private func setFailure(_ taskID: Int, _ error: DownloadError, overwrite: Bool = false) {
            lock.withLock {
                if let current = states[taskID], overwrite || current.failureError == nil { current.failureError = error }
            }
        }

        func fetchBoundedToTempFile(request: URLRequest, maxBytes: Int) async throws -> StreamedDownloadResult {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ielts-media-\(UUID().uuidString).tmp", isDirectory: false)
            let dataTask = sharedSession().dataTask(with: request)
            let taskID = dataTask.taskIdentifier
            let state = TaskState(tempFileURL: tempURL, maxBytes: maxBytes, initialURL: request.url)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let alreadyDone = lock.withLock { () -> Bool in
                        if state.cancelled || state.finished {
                            state.finished = true
                            return true
                        }
                        state.task = dataTask
                        state.continuation = continuation
                        states[taskID] = state
                        return false
                    }
                    if alreadyDone { continuation.resume(throwing: DownloadError.cancelled) } else { dataTask.resume() }
                }
            } onCancel: {
                let activeTask = lock.withLock { () -> URLSessionDataTask? in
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
                setFailure(task.taskIdentifier, .hostNotAllowed(request.url?.host ?? "redirect"), overwrite: true)
                completionHandler(nil)
                task.cancel()
                return
            }
            var sanitized = request
            if let fromHost = response.url?.host?.lowercased(), let toHost = nextURL.host?.lowercased(), fromHost != toHost {
                sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            lock.withLock { states[task.taskIdentifier]?.finalURL = nextURL }
            completionHandler(sanitized)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let taskID = dataTask.taskIdentifier
            func fail(_ err: DownloadError) {
                setFailure(taskID, err)
                completionHandler(.cancel)
            }
            guard let (maxBytes, tempFileURL) = lock.withLock({ () -> (Int, URL)? in
                guard let s = states[taskID], !s.cancelled, !s.finished else { return nil }
                return (s.maxBytes, s.tempFileURL)
            }) else { return completionHandler(.cancel) }
            guard let http = response as? HTTPURLResponse else { return fail(.network("Non-HTTP response")) }
            if http.statusCode != 200 && http.statusCode != 206 {
                let rawRetry = http.statusCode == 429 ? http.value(forHTTPHeaderField: "Retry-After")?.mediaTrimmed : nil
                let retryAfter = rawRetry.flatMap(Double.init).flatMap { ($0.isFinite && $0 > 0) ? min($0, 3600) : nil }
                return fail(.httpStatus(http.statusCode, retryAfter: retryAfter))
            }
            if http.expectedContentLength > Int64(maxBytes) { return fail(.payloadTooLarge(maxBytes)) }
            guard FileManager.default.createFile(atPath: tempFileURL.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: tempFileURL)
            else { return fail(.storage("Failed to create temporary media file")) }
            let accepted = lock.withLock { () -> Bool in
                guard let current = states[taskID], !current.cancelled, !current.finished else { return false }
                current.fileHandle = handle
                current.contentType = http.value(forHTTPHeaderField: "Content-Type")
                if let respURL = http.url { current.finalURL = respURL }
                return true
            }
            if !accepted {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempFileURL)
            }
            completionHandler(accepted ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let taskID = dataTask.taskIdentifier
            let step = lock.withLock { () -> (cancel: Bool, handle: FileHandle?) in
                guard let state = states[taskID], !state.cancelled, !state.finished else { return (true, nil) }
                if state.bytesWritten + data.count > state.maxBytes {
                    state.failureError = .payloadTooLarge(state.maxBytes)
                    return (true, nil)
                }
                if state.headerBytes.count < 64 { state.headerBytes.append(data.prefix(64 - state.headerBytes.count)) }
                state.bytesWritten += data.count
                return (false, state.fileHandle)
            }
            if step.cancel { dataTask.cancel() }
            else if let handle = step.handle {
                do { try handle.write(contentsOf: data) }
                catch {
                    setFailure(taskID, .storage(error.localizedDescription))
                    dataTask.cancel()
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let completed = lock.withLock {
                () -> (TaskState, CheckedContinuation<StreamedDownloadResult, Error>?, FileHandle?)? in
                guard let state = states.removeValue(forKey: task.taskIdentifier), !state.finished else { return nil }
                state.finished = true
                let snap = (state, state.continuation, state.fileHandle)
                state.continuation = nil
                state.task = nil
                state.fileHandle = nil
                return snap
            }
            guard let (state, cont, handle) = completed else { return }
            try? handle?.close()
            let failErr: DownloadError? = state.failureError ?? error.map { err in
                let ns = err as NSError
                return (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) ? .cancelled : .network(err.localizedDescription)
            } ?? (state.bytesWritten == 0 ? .invalidMagicBytes : nil)
            if let failErr {
                try? FileManager.default.removeItem(at: state.tempFileURL)
                cont?.resume(throwing: failErr)
                return
            }
            let resolvedURL = state.finalURL ?? task.originalRequest?.url ?? URL(string: "https://koolearn.com")!
            cont?.resume(returning: (state.tempFileURL, state.headerBytes, state.contentType, resolvedURL))
        }
    }
}
