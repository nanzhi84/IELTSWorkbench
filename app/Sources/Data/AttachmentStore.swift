import CryptoKit
import Darwin
import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(ImageIO)
import ImageIO
#endif

// `struct Darwin.flock` shadows `func flock(int, int)` in Swift's Darwin module on macOS.
@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum AttachmentKind: String, Codable, CaseIterable, Hashable, Sendable {
    case audio, image
    fileprivate var subdirectoryName: String { self == .audio ? "audio" : "images" }
    fileprivate var defaultExtension: String { self == .audio ? "mp3" : "png" }
}

public enum AttachmentStoreError: Error, LocalizedError, Sendable {
    case emptyPayload
    case invalidPath(String)
    case writeFailed(path: String, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .emptyPayload: return "Attachment data must not be empty."
        case .invalidPath(let path): return "Attachment path is invalid or outside attachments directory: \(path)"
        case .writeFailed(let path, let underlying): return "Failed to store attachment at \(path): \(underlying)"
        }
    }
}

#if canImport(AppKit)
public struct DecodedAttachmentBitmap: @unchecked Sendable {
    public let cgImage: CGImage
    public let logicalSize: CGSize
    public let byteCost: Int
}
#endif

/// Content-addressed local attachment storage rooted beside SQLite:
/// `<dbDir>/attachments/{audio,images}/<sha256_16>.<ext>`.
public struct AttachmentStore: Sendable {
    private static let mediaIndexLock = NSLock()
    private static let imageKeyLock = NSLock()
    private static let extensionTrimSet = CharacterSet(charactersIn: ". \t\n\r")
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private struct MediaIndexStatStamp: Equatable {
        let dev: dev_t
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private static var mediaIndexCache: [String: (stamp: MediaIndexStatStamp, index: [String: String])] = [:]
    private static var mutationEpochValue: UInt64 = 1
    public static var currentMutationEpoch: UInt64 { imageKeyLock.withLock { mutationEpochValue } }

    #if canImport(AppKit)
    private static let imageCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.name = "com.ieltsworkbench.attachment.imageCache"
        c.countLimit = 96
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    /// Pure in-memory `path -> versionedKeyPrefix` maps so MainActor `cachedImage` avoids `stat()`/`realpath()`.
    private static var pathVersionCache: [String: String] = [:]
    private static var relativeVersionCache: [String: String] = [:]
    #endif

    public let databasePath: String
    private let baseDirectoryURL: URL
    public let attachmentsDirectoryURL: URL
    private let mediaIndexURL: URL
    private let mediaIndexLockURL: URL

    public init(databasePath: String = DatabaseManager.resolveDatabasePath()) {
        self.databasePath = databasePath
        let base = URL(fileURLWithPath: databasePath).standardizedFileURL.deletingLastPathComponent()
        self.baseDirectoryURL = base
        let attachDir = base.appendingPathComponent("attachments", isDirectory: true)
        self.attachmentsDirectoryURL = attachDir
        self.mediaIndexURL = attachDir.appendingPathComponent("media_url_index.json", isDirectory: false)
        self.mediaIndexLockURL = attachDir.appendingPathComponent(".media_url_index.lock", isDirectory: false)
    }

    private func directoryURL(for kind: AttachmentKind) -> URL {
        attachmentsDirectoryURL.appendingPathComponent(kind.subdirectoryName, isDirectory: true)
    }

    private static func formatDigestPrefix16(_ digest: SHA256.Digest) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for (i, byte) in digest.prefix(8).enumerated() {
            bytes[i * 2] = hexDigits[Int(byte >> 4)]
            bytes[i * 2 + 1] = hexDigits[Int(byte & 0x0F)]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func sanitizeExtension(_ raw: String?, fallback: String) -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: extensionTrimSet).lowercased()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return (!cleaned.isEmpty && cleaned.count <= 8) ? cleaned : fallback
    }

    private static func stripDataPrefix(_ path: String) -> String {
        path.hasPrefix("data/attachments/") ? String(path.dropFirst(5)) : path
    }

    private func requireRemoteKey(_ url: String) throws -> String {
        guard let key = Self.canonicalRemoteURLKey(url) else { throw AttachmentStoreError.invalidPath(url) }
        return key
    }

    @discardableResult
    public func saveAttachment(data: Data, kind: AttachmentKind, preferredExtension: String? = nil) throws -> String {
        try saveData(data, kind: kind, ext: preferredExtension, remoteKey: nil)
    }

    @discardableResult
    public func saveAndRecordCachedMedia(
        data: Data, kind: AttachmentKind, preferredExtension: String? = nil, remoteURL: String
    ) throws -> String {
        try saveData(data, kind: kind, ext: preferredExtension, remoteKey: try requireRemoteKey(remoteURL))
    }

    @discardableResult
    public func saveAttachment(
        fromFileURL sourceURL: URL, kind: AttachmentKind, preferredExtension: String? = nil
    ) throws -> String {
        try saveFile(sourceURL, kind: kind, ext: preferredExtension, remoteKey: nil)
    }

    @discardableResult
    public func saveAndRecordCachedMedia(
        fromFileURL sourceURL: URL, kind: AttachmentKind, preferredExtension: String? = nil, remoteURL: String
    ) throws -> String {
        try saveFile(sourceURL, kind: kind, ext: preferredExtension, remoteKey: try requireRemoteKey(remoteURL))
    }

    private func saveData(_ data: Data, kind: AttachmentKind, ext: String?, remoteKey: String?) throws -> String {
        guard !data.isEmpty else { throw AttachmentStoreError.emptyPayload }
        return try persistPayload(
            hashPrefix: Self.formatDigestPrefix16(SHA256.hash(data: data)), expectedSize: Int64(data.count),
            kind: kind, preferredExtension: ext, remoteURLKey: remoteKey
        ) { try data.write(to: $0, options: [.atomic]) }
    }

    private func saveFile(_ sourceURL: URL, kind: AttachmentKind, ext: String?, remoteKey: String?) throws -> String {
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        do {
            let handle = try FileHandle(forReadingFrom: sourceURL)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                hasher.update(data: chunk)
                totalBytes += Int64(chunk.count)
            }
        } catch {
            throw AttachmentStoreError.writeFailed(path: sourceURL.path, underlying: error.localizedDescription)
        }
        guard totalBytes > 0 else { throw AttachmentStoreError.emptyPayload }
        return try persistPayload(
            hashPrefix: Self.formatDigestPrefix16(hasher.finalize()), expectedSize: totalBytes,
            kind: kind, preferredExtension: ext, remoteURLKey: remoteKey
        ) { try FileManager.default.copyItem(at: sourceURL, to: $0) }
    }

    private func persistPayload(
        hashPrefix: String, expectedSize: Int64, kind: AttachmentKind,
        preferredExtension: String?, remoteURLKey: String?, stageTempFile: (URL) throws -> Void
    ) throws -> String {
        let ext = Self.sanitizeExtension(preferredExtension, fallback: kind.defaultExtension)
        let relPath = "attachments/\(kind.subdirectoryName)/\(hashPrefix).\(ext)"
        let targetDir = directoryURL(for: kind)
        let targetURL = targetDir.appendingPathComponent("\(hashPrefix).\(ext)", isDirectory: false)
        let fm = FileManager.default
        do { try fm.createDirectory(at: targetDir, withIntermediateDirectories: true) }
        catch { throw AttachmentStoreError.writeFailed(path: targetDir.path, underlying: error.localizedDescription) }

        func touchAndRecordUnlocked() throws {
            if Darwin.utimes(targetURL.path, nil) != 0 {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: targetURL.path)
            }
            if let remoteURLKey { try recordCachedMediaUnlocked(key: remoteURLKey, canonicalRelativePath: relPath) }
        }

        if Self.statStamp(forPath: targetURL.path)?.size == expectedSize {
            let reused = try withMediaIndexLock(createDirectory: true) { () throws -> Bool in
                guard Self.statStamp(forPath: targetURL.path)?.size == expectedSize else { return false }
                try touchAndRecordUnlocked()
                return true
            }
            if reused {
                invalidateCachedImageKeys(forAbsolutePath: targetURL.path, relativePath: relPath)
                return relPath
            }
        }

        let tempURL = targetDir.appendingPathComponent(".\(hashPrefix)-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try stageTempFile(tempURL)
            try withMediaIndexLock(createDirectory: true) {
                try Self.moveOrReplace(tempURL, to: targetURL, reuseIfSizeMatches: expectedSize, fileManager: fm)
                try touchAndRecordUnlocked()
            }
            invalidateCachedImageKeys(forAbsolutePath: targetURL.path, relativePath: relPath)
            return relPath
        } catch {
            try? fm.removeItem(at: tempURL)
            throw (error as? AttachmentStoreError)
                ?? AttachmentStoreError.writeFailed(path: targetURL.path, underlying: error.localizedDescription)
        }
    }

    /// Serializes `media_url_index.json` & promote/prune critical sections intra-process (`NSLock`) and cross-process (`flock`).
    private func withMediaIndexLock<T>(createDirectory: Bool = false, shared: Bool = false, _ body: () throws -> T) rethrows -> T {
        try Self.mediaIndexLock.withLock {
            if createDirectory { try? FileManager.default.createDirectory(at: attachmentsDirectoryURL, withIntermediateDirectories: true) }
            var fd: Int32 = shared ? Darwin.open(mediaIndexLockURL.path, O_RDONLY | O_CLOEXEC) : -1
            if fd < 0 { fd = Darwin.open(mediaIndexLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o644)) }
            if fd >= 0 { while bsdFlock(fd, shared ? LOCK_SH : LOCK_EX) != 0 && errno == EINTR {} }
            defer {
                if fd >= 0 {
                    _ = bsdFlock(fd, LOCK_UN)
                    _ = Darwin.close(fd)
                }
            }
            return try body()
        }
    }

    private static func moveOrReplace(
        _ tempURL: URL, to targetURL: URL, reuseIfSizeMatches expectedSize: Int64? = nil, fileManager fm: FileManager
    ) throws {
        do {
            try fm.moveItem(at: tempURL, to: targetURL)
        } catch let nsError as NSError
            where (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileWriteFileExists.rawValue)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EEXIST))
                || fm.fileExists(atPath: targetURL.path)
        {
            if let expectedSize, statStamp(forPath: targetURL.path)?.size == expectedSize {
                try? fm.removeItem(at: tempURL)
                return
            }
            _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
        }
    }

    // MARK: - Durable Proactive Media URL Index

    private func scanLookupKeys(_ keys: [String], in index: inout [String: String], removeStale: Bool) -> (found: String?, mutated: Bool) {
        var mutated = false
        for key in keys {
            guard let stored = index[key] else { continue }
            if let r = resolveCanonical(for: stored), let canonical = r.canonicalRelative,
               (Self.statStamp(forPath: r.absPath)?.size ?? 0) > 0 { return (canonical, mutated) }
            if removeStale { index.removeValue(forKey: key) }
            mutated = true
        }
        return (nil, mutated)
    }

    public func cachedRelativePath(forRemoteURL urlString: String) -> String? {
        guard let primary = Self.canonicalRemoteURLKey(urlString) else { return nil }
        let keys: [String] = primary.hasPrefix("https://") ? [primary, "http://" + primary.dropFirst(8)]
            : (primary.hasPrefix("http://") ? [primary, "https://" + primary.dropFirst(7)] : [primary])
        let fast = withMediaIndexLock(shared: true) { () -> (found: String?, mutated: Bool) in
            var index = loadMediaIndexUnlocked()
            return index.isEmpty ? (nil, false) : scanLookupKeys(keys, in: &index, removeStale: false)
        }
        guard fast.mutated else { return fast.found }
        return withMediaIndexLock(shared: false) {
            var index = loadMediaIndexUnlocked()
            let res = scanLookupKeys(keys, in: &index, removeStale: true)
            if res.mutated { try? saveMediaIndexUnlocked(index) }
            return res.found
        }
    }

    public func recordCachedMedia(remoteURL urlString: String, relativePath: String) throws {
        let key = try requireRemoteKey(urlString)
        guard let canonical = resolveCanonical(for: relativePath)?.canonicalRelative else {
            throw AttachmentStoreError.invalidPath(relativePath)
        }
        try withMediaIndexLock(createDirectory: true) { try recordCachedMediaUnlocked(key: key, canonicalRelativePath: canonical) }
    }

    public func protectedRelativePaths() -> Set<String> { withMediaIndexLock(shared: true) { protectedRelativePathsUnlocked() } }

    private func recordCachedMediaUnlocked(key: String, canonicalRelativePath canonical: String) throws {
        var index = loadMediaIndexUnlocked()
        guard index[key] != canonical else { return }
        index[key] = canonical
        try saveMediaIndexUnlocked(index)
    }

    private func protectedRelativePathsUnlocked() -> Set<String> {
        let index = loadMediaIndexUnlocked()
        guard !index.isEmpty else { return [] }
        let rootPrefix = Self.canonicalResolvedPath(attachmentsDirectoryURL)
        return Set(index.values.compactMap { rawPath in
            guard let r = resolveCanonical(for: rawPath, resolvedRootPrefix: rootPrefix),
                  let canonical = r.canonicalRelative, Darwin.access(r.absPath, F_OK) == 0 else { return nil }
            return canonical
        })
    }

    private static func statStamp(forPath path: String) -> MediaIndexStatStamp? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        return MediaIndexStatStamp(
            dev: st.st_dev, ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: Int64(st.st_size)
        )
    }

    private static func storeCachedMediaIndex(_ index: [String: String], stamp: MediaIndexStatStamp, path: String) {
        if mediaIndexCache.count >= 32 { mediaIndexCache.removeAll(keepingCapacity: true) }
        mediaIndexCache[path] = (stamp, index)
    }

    private func loadMediaIndexUnlocked() -> [String: String] {
        let path = mediaIndexURL.path
        if let stamp = Self.statStamp(forPath: path) {
            if let cached = Self.mediaIndexCache[path], cached.stamp == stamp { return cached.index }
            if let data = try? Data(contentsOf: mediaIndexURL), !data.isEmpty,
               let decoded = try? LenientJSON.decoder.decode([String: String].self, from: data)
            {
                Self.storeCachedMediaIndex(decoded, stamp: stamp, path: path)
                return decoded
            }
        }
        Self.mediaIndexCache.removeValue(forKey: path)
        return [:]
    }

    private func saveMediaIndexUnlocked(_ index: [String: String]) throws {
        let fm = FileManager.default
        let tempURL = attachmentsDirectoryURL.appendingPathComponent(".media_url_index-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try fm.createDirectory(at: attachmentsDirectoryURL, withIntermediateDirectories: true)
            try LenientJSON.sortedEncoder.encode(index).write(to: tempURL, options: [.atomic])
            try Self.moveOrReplace(tempURL, to: mediaIndexURL, fileManager: fm)
            let path = mediaIndexURL.path
            if let stamp = Self.statStamp(forPath: path) { Self.storeCachedMediaIndex(index, stamp: stamp, path: path) }
            else { Self.mediaIndexCache.removeValue(forKey: path) }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw AttachmentStoreError.writeFailed(path: mediaIndexURL.path, underlying: error.localizedDescription)
        }
    }

    internal static func canonicalRemoteURLKey(_ raw: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return nil }
        if var comps = URLComponents(string: trimmed) {
            comps.scheme = comps.scheme?.lowercased()
            comps.host = comps.host?.lowercased()
            if let normalized = comps.string, !normalized.isEmpty { return normalized }
        }
        return trimmed
    }

    private static func canonicalResolvedPath(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

    private func resolveCanonical(
        for relativePath: String, resolvedRootPrefix: String? = nil
    ) -> (absPath: String, canonicalRelative: String?)? {
        guard let trimmed = DataDomainUtil.nonEmpty(relativePath) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") { return nil }
        let normalized = trimmed.utf8.contains(0x5C) ? trimmed.replacingOccurrences(of: "\\", with: "/") : trimmed
        if normalized.contains("..") && normalized.split(separator: "/").contains("..") { return nil }
        let candidate = normalized.hasPrefix("/")
            ? URL(fileURLWithPath: (normalized as NSString).expandingTildeInPath).standardizedFileURL
            : baseDirectoryURL.appendingPathComponent(Self.stripDataPrefix(normalized)).standardizedFileURL
        let rootPrefix = resolvedRootPrefix ?? Self.canonicalResolvedPath(attachmentsDirectoryURL)
        let candidatePath = Self.canonicalResolvedPath(candidate)
        if candidatePath == rootPrefix { return (candidatePath, nil) }
        if candidatePath.hasPrefix(rootPrefix + "/") {
            let suffix = candidatePath.dropFirst(rootPrefix.count + 1)
            return (candidatePath, suffix.isEmpty ? nil : "attachments/\(suffix)")
        }
        return normalized.hasPrefix("/") ? (candidatePath, nil) : nil
    }

    public func resolveAbsoluteURL(forRelativePath relativePath: String) -> URL? {
        resolveCanonical(for: relativePath).map { URL(fileURLWithPath: $0.absPath) }
    }

    public func existingFileURL(forRelativePath relativePath: String) -> URL? {
        guard let r = resolveCanonical(for: relativePath), Darwin.access(r.absPath, F_OK) == 0 else { return nil }
        return URL(fileURLWithPath: r.absPath)
    }

    @discardableResult
    public func pruneOrphanAttachments(
        referencedPaths: Set<String>, minimumAgeSeconds: TimeInterval = 60,
        now: Date = Date(), shouldContinue: () -> Bool = { true }
    ) -> Int {
        guard shouldContinue() else { return 0 }
        let rootPrefix = Self.canonicalResolvedPath(attachmentsDirectoryURL)
        var canonicalReferenced = protectedRelativePaths()
        for raw in referencedPaths {
            if let c = resolveCanonical(for: raw, resolvedRootPrefix: rootPrefix)?.canonicalRelative { canonicalReferenced.insert(c) }
        }

        let fm = FileManager.default
        let keySet: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let keys = Array(keySet)
        let staleTempAge = max(minimumAgeSeconds, 3600)
        var deletedCount = 0
        func removeIfStaleTemp(_ url: URL, mtime: Date?) {
            if let mtime, now.timeIntervalSince(mtime) >= staleTempAge { try? fm.removeItem(at: url) }
        }

        for kind in AttachmentKind.allCases {
            guard shouldContinue() else { return deletedCount }
            for fileURL in (try? fm.contentsOfDirectory(at: directoryURL(for: kind), includingPropertiesForKeys: keys)) ?? [] {
                let rv = try? fileURL.resourceValues(forKeys: keySet)
                guard rv?.isRegularFile == true else { continue }
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || name.hasSuffix(".tmp") {
                    if name.hasSuffix(".tmp") { removeIfStaleTemp(fileURL, mtime: rv?.contentModificationDate) }
                    continue
                }
                let rel = "attachments/\(kind.subdirectoryName)/\(name)"
                if canonicalReferenced.contains(rel) { continue }
                if minimumAgeSeconds > 0, let mtime = rv?.contentModificationDate,
                   now.timeIntervalSince(mtime) < minimumAgeSeconds { continue }
                guard shouldContinue() else { return deletedCount }
                let didDelete = withMediaIndexLock { () -> Bool in
                    if protectedRelativePathsUnlocked().contains(rel) { return false }
                    if let st = Self.statStamp(forPath: fileURL.path) {
                        let age = now.timeIntervalSince1970 - (TimeInterval(st.mtimeSec) + TimeInterval(st.mtimeNsec) / 1_000_000_000.0)
                        if minimumAgeSeconds > 0 ? (age < minimumAgeSeconds) : (age < 0) { return false }
                    }
                    return (try? fm.removeItem(at: fileURL)) != nil
                }
                if didDelete {
                    deletedCount += 1
                    invalidateCachedImageKeys(forAbsolutePath: fileURL.path, relativePath: rel)
                }
            }
        }
        for fileURL in (try? fm.contentsOfDirectory(at: attachmentsDirectoryURL, includingPropertiesForKeys: keys)) ?? []
        where fileURL.lastPathComponent.hasPrefix(".media_url_index-") && fileURL.lastPathComponent.hasSuffix(".tmp") {
            let rv = try? fileURL.resourceValues(forKeys: keySet)
            if rv?.isRegularFile == true { removeIfStaleTemp(fileURL, mtime: rv?.contentModificationDate) }
        }
        return deletedCount
    }

    // MARK: - Thread-Safe Image Cache & Downsampling

    private func invalidateCachedImageKeys(forAbsolutePath absPath: String, relativePath: String?) {
        Self.imageKeyLock.withLock {
            Self.mutationEpochValue &+= 1
            #if canImport(AppKit)
            let canonical = Self.canonicalResolvedPath(URL(fileURLWithPath: absPath))
            Self.pathVersionCache.removeValue(forKey: absPath)
            Self.pathVersionCache.removeValue(forKey: canonical)
            if let relativePath { Self.relativeVersionCache.removeValue(forKey: "\(baseDirectoryURL.path)|\(relativePath)") }
            let prefix = canonical + "|"
            Self.relativeVersionCache = Self.relativeVersionCache.filter { !$0.value.hasPrefix(prefix) }
            #endif
        }
    }

    public func purgeMemoryCaches() { Self.purgeAllMemoryCaches() }

    public static func purgeAllMemoryCaches() {
        imageKeyLock.withLock {
            mutationEpochValue &+= 1
            #if canImport(AppKit)
            imageCache.removeAllObjects()
            pathVersionCache.removeAll(keepingCapacity: false)
            relativeVersionCache.removeAll(keepingCapacity: false)
            #endif
        }
        mediaIndexLock.withLock { mediaIndexCache.removeAll(keepingCapacity: false) }
    }

    #if canImport(AppKit)
    @inline(__always) private static func positive(_ value: CGFloat?) -> CGFloat? {
        value.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    @inline(__always) private static func pixelSizeSuffix(for maxPixelSize: CGFloat?) -> String {
        positive(maxPixelSize).map { "px\(Int($0.rounded()))" } ?? "full"
    }

    private static func setBoundedVersion(_ value: String, forKey key: String, into dict: inout [String: String]) {
        if dict.count >= 512 && dict[key] == nil { dict.removeAll(keepingCapacity: true) }
        dict[key] = value
    }

    private static func computeAndRecordVersionPrefix(for fileURL: URL, relativeLookupKey: String? = nil) -> String {
        let rawPath = fileURL.path
        let canonical = canonicalResolvedPath(fileURL)
        let prefix = statStamp(forPath: canonical).map {
            "\(canonical)|\(Int64($0.mtimeSec) * 1000 + Int64($0.mtimeNsec / 1_000_000))|\($0.size)"
        } ?? canonical
        imageKeyLock.withLock {
            setBoundedVersion(prefix, forKey: rawPath, into: &pathVersionCache)
            if canonical != rawPath { pathVersionCache[canonical] = prefix }
            if let relativeLookupKey { setBoundedVersion(prefix, forKey: relativeLookupKey, into: &relativeVersionCache) }
        }
        return prefix
    }

    /// O(1) pure in-memory cache lookup with ZERO `stat()`/`access()`/`realpath()` syscalls.
    public static func cachedImage(atPath rawPath: String, maxPixelSize: CGFloat? = nil) -> NSImage? {
        let prefix = imageKeyLock.withLock {
            pathVersionCache[rawPath]
                ?? ((rawPath.hasPrefix("/var/") || rawPath.hasPrefix("/tmp/")) ? pathVersionCache["/private" + rawPath] : nil)
        }
        return prefix.flatMap { imageCache.object(forKey: "\($0)|\(pixelSizeSuffix(for: maxPixelSize))" as NSString) }
    }

    public func cachedImage(forRelativePath relativePath: String, maxPixelSize: CGFloat? = nil) -> NSImage? {
        let suffix = Self.pixelSizeSuffix(for: maxPixelSize)
        func lookupRel(_ rel: String) -> NSImage? {
            let key = "\(baseDirectoryURL.path)|\(rel)"
            return Self.imageKeyLock.withLock({ Self.relativeVersionCache[key] })
                .flatMap { Self.imageCache.object(forKey: "\($0)|\(suffix)" as NSString) }
        }
        if let hit = lookupRel(relativePath) { return hit }
        guard let trimmed = DataDomainUtil.nonEmpty(relativePath) else { return nil }
        if trimmed != relativePath, let hit = lookupRel(trimmed) { return hit }
        let expanded = trimmed.hasPrefix("/") ? trimmed : "\(baseDirectoryURL.path)/\(Self.stripDataPrefix(trimmed))"
        return Self.cachedImage(atPath: expanded, maxPixelSize: maxPixelSize)
    }

    public func cachedImage(at fileURL: URL, maxPixelSize: CGFloat? = nil) -> NSImage? {
        Self.cachedImage(atPath: fileURL.path, maxPixelSize: maxPixelSize)
    }

    public func loadImage(forRelativePath relativePath: String, maxPixelSize: CGFloat? = nil) -> NSImage? {
        existingFileURL(forRelativePath: relativePath).flatMap {
            Self.loadImageInternal(at: $0, maxPixelSize: maxPixelSize, relativeLookupKey: "\(baseDirectoryURL.path)|\(relativePath)")
        }
    }

    public static func loadImage(atPath path: String, maxPixelSize: CGFloat? = nil) -> NSImage? {
        loadImageInternal(at: URL(fileURLWithPath: path), maxPixelSize: maxPixelSize, relativeLookupKey: nil)
    }

    private static func loadImageInternal(at fileURL: URL, maxPixelSize: CGFloat?, relativeLookupKey: String?) -> NSImage? {
        let prefix = computeAndRecordVersionPrefix(for: fileURL, relativeLookupKey: relativeLookupKey)
        let key = "\(prefix)|\(pixelSizeSuffix(for: maxPixelSize))" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let bitmap = decodeBitmap(atPath: fileURL.path, maxPixelSize: maxPixelSize) else { return nil }
        let image = NSImage(cgImage: bitmap.cgImage, size: bitmap.logicalSize)
        imageCache.setObject(image, forKey: key, cost: bitmap.byteCost)
        return image
    }

    public static func decodeBitmap(atPath path: String, maxPixelSize: CGFloat? = nil) -> DecodedAttachmentBitmap? {
        let fileURL = URL(fileURLWithPath: path)
        let cap = positive(maxPixelSize)
        func make(_ cg: CGImage, size: CGSize? = nil) -> DecodedAttachmentBitmap {
            DecodedAttachmentBitmap(
                cgImage: cg, logicalSize: size ?? CGSize(width: cg.width, height: cg.height),
                byteCost: max(1, cg.bytesPerRow * cg.height)
            )
        }
        #if canImport(ImageIO)
        if let source = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let prop: (CFString) -> CGFloat? = { positive(props?[$0] as? CGFloat) }
            let (pw, ph) = (prop(kCGImagePropertyPixelWidth) ?? 0, prop(kCGImagePropertyPixelHeight) ?? 0)
            let (dpiW, dpiH) = (prop(kCGImagePropertyDPIWidth) ?? 72, prop(kCGImagePropertyDPIHeight) ?? 72)
            let downsample = cap.map { (pw == 0 && ph == 0) || max(pw, ph) > $0 } ?? false
            let cgImage: CGImage? = (downsample ? cap : nil).flatMap {
                CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(1, Int($0.rounded())),
                ] as CFDictionary)
            } ?? CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            if let cgImage {
                let logical = (!downsample && pw > 0 && ph > 0) ? CGSize(width: pw / (dpiW / 72), height: ph / (dpiH / 72)) : nil
                return make(cgImage, size: logical)
            }
        }
        #endif
        guard let fallback = NSImage(contentsOf: fileURL),
              let cgImage = fallback.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let logical = (positive(fallback.size.width) != nil && positive(fallback.size.height) != nil) ? fallback.size : nil
        return make(cgImage, size: logical)
    }
    #endif
}
