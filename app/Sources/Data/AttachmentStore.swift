import CryptoKit
import Darwin
import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(ImageIO)
import ImageIO
#endif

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
    case lockFailed(path: String, errno: Int32)
    case corruptedIndex(path: String, backupPath: String?, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .emptyPayload: return "Attachment data must not be empty."
        case .invalidPath(let path): return "Attachment path is invalid or outside attachments directory: \(path)"
        case .writeFailed(let path, let underlying): return "Failed to store attachment at \(path): \(underlying)"
        case .lockFailed(let path, let code):
            return "Failed to acquire attachment index lock at \(path) (errno=\(code): \(String(cString: strerror(code))))."
        case .corruptedIndex(let path, let backupPath, let underlying):
            let suffix = backupPath.map { " Backup saved to \($0)." } ?? " Backup could not be created."
            return "Attachment media index at \(path) is corrupted (\(underlying)).\(suffix)"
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

public struct AttachmentStore: Sendable {
    private final class ReadWriteLock: @unchecked Sendable {
        private let lock: UnsafeMutablePointer<pthread_rwlock_t>

        init() {
            lock = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)
            let rc = pthread_rwlock_init(lock, nil)
            precondition(rc == 0, "pthread_rwlock_init failed with errno=\(rc)")
        }

        deinit {
            _ = pthread_rwlock_destroy(lock)
            lock.deallocate()
        }

        func withReadLock<T>(_ body: () throws -> T) rethrows -> T {
            let rc = pthread_rwlock_rdlock(lock)
            precondition(rc == 0, "pthread_rwlock_rdlock failed with errno=\(rc)")
            defer {
                _ = pthread_rwlock_unlock(lock)
            }
            return try body()
        }

        func withWriteLock<T>(_ body: () throws -> T) rethrows -> T {
            let rc = pthread_rwlock_wrlock(lock)
            precondition(rc == 0, "pthread_rwlock_wrlock failed with errno=\(rc)")
            defer {
                _ = pthread_rwlock_unlock(lock)
            }
            return try body()
        }
    }

    private static let mediaIndexLock = ReadWriteLock()
    private static let mediaIndexCacheLock = NSLock()
    private static let corruptBackupLock = NSLock()
    private static let imageKeyLock = NSLock()
    private static let mediaIndexFlushQueue = DispatchQueue(
        label: "com.ieltsworkbench.attachment.mediaIndexFlush",
        qos: .utility
    )
    private static let pendingTouchFlushDelay: TimeInterval = 1.0
    private static let extensionTrimSet = CharacterSet(charactersIn: ". \t\n\r")
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private struct MediaIndexStatStamp: Equatable {
        let dev: dev_t
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    public static let defaultStalePrefetchTTL: TimeInterval = 7 * 24 * 60 * 60

    private struct MediaIndexEntry: Equatable, Codable {
        var path: String
        var lastAccessedAt: Int64

        enum CodingKeys: String, CodingKey {
            case path
            case lastAccessedAt = "last_accessed_at"
        }

        init(path: String, lastAccessedAt: Int64) {
            self.path = path
            self.lastAccessedAt = max(0, lastAccessedAt)
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let legacyPath = try? single.decode(String.self)
            {
                self.path = legacyPath
                self.lastAccessedAt = 0
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.path = try container.decode(String.self, forKey: .path)
            if let intTs = try? container.decodeIfPresent(Int64.self, forKey: .lastAccessedAt) {
                self.lastAccessedAt = max(0, intTs)
            } else if let dblTs = try? container.decodeIfPresent(Double.self, forKey: .lastAccessedAt), dblTs.isFinite {
                self.lastAccessedAt = max(0, Int64(dblTs))
            } else {
                self.lastAccessedAt = 0
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(path, forKey: .path)
            try container.encode(lastAccessedAt, forKey: .lastAccessedAt)
        }
    }

    private enum MediaIndexLoadResult {
        case loaded([String: MediaIndexEntry])
        case missing
        case corrupted(reason: String, backupPath: String?)
    }

    private struct PendingMediaIndexMutations {
        var touches: [String: Int64] = [:]
        var removals: Set<String> = []
        var workItem: DispatchWorkItem?
        var generation: UInt64
    }

    private struct LookupScanResult {
        let found: String?
        let touchedKey: String?
        let staleKeys: [String]
    }

    private static var mediaIndexCache: [String: (stamp: MediaIndexStatStamp, index: [String: MediaIndexEntry])] = [:]
    private static var pendingMediaIndexMutations: [String: PendingMediaIndexMutations] = [:]
    private static var pendingMutationGeneration: UInt64 = 1
    private static var backedUpCorruptStamps: [String: (stamp: MediaIndexStatStamp, backupPath: String)] = [:]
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

    private static var pathVersionCache: [String: String] = [:]
    private static var relativeVersionCache: [String: String] = [:]
    #endif

    public let databasePath: String
    private let baseDirectoryURL: URL
    public let attachmentsDirectoryURL: URL
    private let resolvedAttachmentsRootPrefix: String
    public let tempDirectoryURL: URL
    private let mediaIndexURL: URL
    private let mediaIndexLockURL: URL

    public static func defaultDirectoryURL(
        databasePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let databasePath {
            let base = URL(fileURLWithPath: databasePath).standardizedFileURL.deletingLastPathComponent()
            return base.appendingPathComponent("attachments", isDirectory: true)
        }
        if let override = DataDomainUtil.nonEmpty(environment["IELTS_ATTACHMENTS_DIR"]) {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        let resolvedDB = DatabaseManager.resolveDatabasePath(environment: environment)
        let base = URL(fileURLWithPath: resolvedDB).standardizedFileURL.deletingLastPathComponent()
        return base.appendingPathComponent("attachments", isDirectory: true)
    }

    public init(
        databasePath: String? = nil,
        attachmentsDirectoryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let resolvedDBPath = databasePath ?? DatabaseManager.resolveDatabasePath(environment: environment)
        self.databasePath = resolvedDBPath
        let attachDir: URL = if let attachmentsDirectoryURL {
            attachmentsDirectoryURL.standardizedFileURL
        } else {
            Self.defaultDirectoryURL(databasePath: databasePath, environment: environment)
        }
        self.baseDirectoryURL = attachDir.deletingLastPathComponent()
        self.attachmentsDirectoryURL = attachDir
        self.resolvedAttachmentsRootPrefix = Self.canonicalResolvedPath(attachDir)
        self.tempDirectoryURL = attachDir.appendingPathComponent(".tmp", isDirectory: true)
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

    public func prepareStreamingTempFileURL(prefix: String = "media") throws -> URL {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        } catch {
            ObsLog.attachments.error("Failed creating attachments temp directory \(tempDirectoryURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw AttachmentStoreError.writeFailed(path: tempDirectoryURL.path, underlying: error.localizedDescription)
        }
        let cleaned = prefix.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        let safePrefix = cleaned.isEmpty ? "media" : String(cleaned.prefix(24))
        return tempDirectoryURL.appendingPathComponent(".\(safePrefix)-\(UUID().uuidString).tmp", isDirectory: false)
    }

    @discardableResult
    public func commitStreamedCachedMedia(
        tempFileURL: URL, sha256Digest: SHA256.Digest, byteCount: Int64, kind: AttachmentKind,
        preferredExtension: String? = nil, remoteURL: String? = nil, now: Date = Date()
    ) throws -> String {
        try commitStreamedAttachment(
            tempFileURL: tempFileURL, sha256HexPrefix16: Self.formatDigestPrefix16(sha256Digest),
            byteCount: byteCount, kind: kind, preferredExtension: preferredExtension, remoteURL: remoteURL, now: now
        )
    }

    @discardableResult
    public func commitStreamedAttachment(
        tempFileURL: URL, sha256HexPrefix16: String, byteCount: Int64, kind: AttachmentKind,
        preferredExtension: String? = nil, remoteURL: String? = nil, now: Date = Date()
    ) throws -> String {
        let fm = FileManager.default
        let hash = sha256HexPrefix16.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isValidHex16 = hash.count == 16 && hash.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
        guard isValidHex16 else {
            try? fm.removeItem(at: tempFileURL)
            throw AttachmentStoreError.invalidPath(sha256HexPrefix16)
        }
        guard byteCount > 0 else {
            try? fm.removeItem(at: tempFileURL)
            throw AttachmentStoreError.emptyPayload
        }
        let remoteKey: String?
        do {
            remoteKey = try remoteURL.map(requireRemoteKey)
        } catch {
            try? fm.removeItem(at: tempFileURL)
            throw error
        }
        return try persistStreamedTempFile(
            tempFileURL: tempFileURL, hashPrefix: hash, expectedSize: byteCount,
            kind: kind, preferredExtension: preferredExtension, remoteURLKey: remoteKey, now: now
        )
    }

    private struct PreparedAttachmentTarget {
        let relPath: String
        let targetDir: URL
        let targetURL: URL
    }

    private func prepareAttachmentTarget(
        hashPrefix: String,
        kind: AttachmentKind,
        preferredExtension: String?,
        cleanupOnDirectoryError tempFileURL: URL? = nil,
        fileManager fm: FileManager = .default
    ) throws -> PreparedAttachmentTarget {
        let ext = Self.sanitizeExtension(preferredExtension, fallback: kind.defaultExtension)
        let relPath = "attachments/\(kind.subdirectoryName)/\(hashPrefix).\(ext)"
        let targetDir = directoryURL(for: kind)
        let targetURL = targetDir.appendingPathComponent("\(hashPrefix).\(ext)", isDirectory: false)
        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            if let tempFileURL { try? fm.removeItem(at: tempFileURL) }
            ObsLog.attachments.error("Failed creating attachment directory \(targetDir.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw AttachmentStoreError.writeFailed(path: targetDir.path, underlying: error.localizedDescription)
        }
        return PreparedAttachmentTarget(relPath: relPath, targetDir: targetDir, targetURL: targetURL)
    }

    private func touchAndRecordUnlocked(
        targetURL: URL,
        relPath: String,
        remoteURLKey: String?,
        now: Date,
        fileManager fm: FileManager = .default
    ) throws {
        if Darwin.utimes(targetURL.path, nil) != 0 {
            do {
                try fm.setAttributes([.modificationDate: now], ofItemAtPath: targetURL.path)
            } catch {
                ObsLog.attachments.warning("Failed refreshing mtime for \(targetURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if let remoteURLKey {
            try recordCachedMediaUnlocked(key: remoteURLKey, canonicalRelativePath: relPath, now: now)
        }
    }

    private func commitTempFile(
        _ tempFileURL: URL,
        to target: PreparedAttachmentTarget,
        expectedSize: Int64,
        remoteURLKey: String?,
        now: Date,
        failureAction: String,
        fileManager fm: FileManager = .default,
        stageTempFile: (URL) throws -> Void = { _ in },
        placeFile: (URL, URL, Int64?, FileManager) throws -> Void
    ) throws -> String {
        do {
            try stageTempFile(tempFileURL)
            try withMediaIndexLock(createDirectory: true) {
                try placeFile(tempFileURL, target.targetURL, expectedSize, fm)
                try touchAndRecordUnlocked(
                    targetURL: target.targetURL,
                    relPath: target.relPath,
                    remoteURLKey: remoteURLKey,
                    now: now,
                    fileManager: fm
                )
            }
            invalidateCachedImageKeys(forAbsolutePath: target.targetURL.path, relativePath: target.relPath)
            return target.relPath
        } catch {
            try? fm.removeItem(at: tempFileURL)
            ObsLog.attachments.error("Failed \(failureAction, privacy: .public) \(target.targetURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw (error as? AttachmentStoreError)
                ?? AttachmentStoreError.writeFailed(path: target.targetURL.path, underlying: error.localizedDescription)
        }
    }

    private func persistStreamedTempFile(
        tempFileURL: URL, hashPrefix: String, expectedSize: Int64, kind: AttachmentKind,
        preferredExtension: String?, remoteURLKey: String?, now: Date
    ) throws -> String {
        let fm = FileManager.default
        let target = try prepareAttachmentTarget(
            hashPrefix: hashPrefix,
            kind: kind,
            preferredExtension: preferredExtension,
            cleanupOnDirectoryError: tempFileURL,
            fileManager: fm
        )
        return try commitTempFile(
            tempFileURL,
            to: target,
            expectedSize: expectedSize,
            remoteURLKey: remoteURLKey,
            now: now,
            failureAction: "committing streamed attachment",
            fileManager: fm,
            placeFile: Self.atomicRenameOrReplace
        )
    }

    @discardableResult
    public func sweepStaleTempFiles(olderThan ageSeconds: TimeInterval = 3600, now: Date = Date()) -> Int {
        let fm = FileManager.default
        let keySet: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let keys = Array(keySet)
        var removed = 0

        func sweepDirectory(_ dir: URL, match: (String) -> Bool) {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
            for fileURL in entries {
                let name = fileURL.lastPathComponent
                guard match(name) else { continue }
                let rv = try? fileURL.resourceValues(forKeys: keySet)
                guard rv?.isRegularFile == true else { continue }
                if ageSeconds > 0 {
                    guard let mtime = rv?.contentModificationDate, now.timeIntervalSince(mtime) >= ageSeconds else { continue }
                }
                do {
                    try fm.removeItem(at: fileURL)
                    removed += 1
                } catch {
                    ObsLog.attachments.warning("Failed removing stale temp file \(fileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        sweepDirectory(tempDirectoryURL) { $0.hasSuffix(".tmp") }
        for kind in AttachmentKind.allCases {
            sweepDirectory(directoryURL(for: kind)) { $0.hasSuffix(".tmp") }
        }
        sweepDirectory(attachmentsDirectoryURL) { $0.hasPrefix(".media_url_index-") && $0.hasSuffix(".tmp") }
        return removed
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
            ObsLog.attachments.error("Failed reading source attachment \(sourceURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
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
        let fm = FileManager.default
        let target = try prepareAttachmentTarget(
            hashPrefix: hashPrefix,
            kind: kind,
            preferredExtension: preferredExtension,
            fileManager: fm
        )
        let now = Date()

        if Self.statStamp(forPath: target.targetURL.path)?.size == expectedSize {
            let reused = try withMediaIndexLock(createDirectory: true) { () throws -> Bool in
                guard Self.statStamp(forPath: target.targetURL.path)?.size == expectedSize else { return false }
                try touchAndRecordUnlocked(
                    targetURL: target.targetURL,
                    relPath: target.relPath,
                    remoteURLKey: remoteURLKey,
                    now: now,
                    fileManager: fm
                )
                return true
            }
            if reused {
                invalidateCachedImageKeys(forAbsolutePath: target.targetURL.path, relativePath: target.relPath)
                return target.relPath
            }
        }

        let tempURL = target.targetDir.appendingPathComponent(".\(hashPrefix)-\(UUID().uuidString).tmp", isDirectory: false)
        return try commitTempFile(
            tempURL,
            to: target,
            expectedSize: expectedSize,
            remoteURLKey: remoteURLKey,
            now: now,
            failureAction: "persisting attachment",
            fileManager: fm,
            stageTempFile: stageTempFile,
            placeFile: Self.moveOrReplace
        )
    }

    private func withMediaIndexLock<T>(createDirectory: Bool = false, shared: Bool = false, _ body: () throws -> T) throws -> T {
        func execute() throws -> T {
            if createDirectory {
                do {
                    try FileManager.default.createDirectory(at: attachmentsDirectoryURL, withIntermediateDirectories: true)
                } catch {
                    ObsLog.attachments.error("Failed creating attachments dir for lock \(attachmentsDirectoryURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    throw AttachmentStoreError.writeFailed(path: attachmentsDirectoryURL.path, underlying: error.localizedDescription)
                }
            }
            var fd: Int32 = shared ? Darwin.open(mediaIndexLockURL.path, O_RDONLY | O_CLOEXEC) : -1
            var openErrno: Int32 = fd < 0 ? errno : 0
            if fd < 0 {
                fd = Darwin.open(mediaIndexLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o644))
                openErrno = fd < 0 ? errno : 0
            }
            guard fd >= 0 else {
                ObsLog.attachments.error("Failed opening media index lock \(mediaIndexLockURL.path, privacy: .public): errno=\(openErrno)")
                throw AttachmentStoreError.lockFailed(path: mediaIndexLockURL.path, errno: openErrno)
            }
            defer {
                _ = bsdFlock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            let lockOp: Int32 = shared ? LOCK_SH : LOCK_EX
            while true {
                if bsdFlock(fd, lockOp) == 0 { break }
                let flockErr = errno
                if flockErr == EINTR { continue }
                ObsLog.attachments.error("Failed acquiring flock(\(shared ? "SH" : "EX", privacy: .public)) on \(mediaIndexLockURL.path, privacy: .public): errno=\(flockErr)")
                throw AttachmentStoreError.lockFailed(path: mediaIndexLockURL.path, errno: flockErr)
            }
            return try body()
        }
        if shared {
            return try Self.mediaIndexLock.withReadLock { try execute() }
        } else {
            return try Self.mediaIndexLock.withWriteLock { try execute() }
        }
    }

    private static func atomicRenameOrReplace(
        _ tempURL: URL, to targetURL: URL, reuseIfSizeMatches expectedSize: Int64? = nil, fileManager fm: FileManager
    ) throws {
        if let expectedSize, statStamp(forPath: targetURL.path)?.size == expectedSize {
            try? fm.removeItem(at: tempURL)
            return
        }
        if Darwin.rename(tempURL.path, targetURL.path) == 0 { return }
        let renameErr = errno
        if renameErr == EXDEV {
            let stagedURL = targetURL.deletingLastPathComponent()
                .appendingPathComponent(".staged-\(UUID().uuidString).tmp", isDirectory: false)
            do {
                try fm.copyItem(at: tempURL, to: stagedURL)
                try moveOrReplace(stagedURL, to: targetURL, reuseIfSizeMatches: expectedSize, fileManager: fm)
                try? fm.removeItem(at: tempURL)
                return
            } catch {
                try? fm.removeItem(at: stagedURL)
                throw error
            }
        }
        try moveOrReplace(tempURL, to: targetURL, reuseIfSizeMatches: expectedSize, fileManager: fm)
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

    private static func remoteURLVariants(for raw: String) -> [String] {
        var keys: [String] = []
        func appendWithSchemeVariant(_ key: String) {
            if !keys.contains(key) { keys.append(key) }
            if key.hasPrefix("https://") {
                let alt = "http://" + key.dropFirst(8)
                if !keys.contains(alt) { keys.append(alt) }
            } else if key.hasPrefix("http://") {
                let alt = "https://" + key.dropFirst(7)
                if !keys.contains(alt) { keys.append(alt) }
            }
        }
        if let primary = canonicalRemoteURLKey(raw) { appendWithSchemeVariant(primary) }
        if let legacy = legacyRemoteURLKey(raw) { appendWithSchemeVariant(legacy) }
        return keys
    }

    private func scanLookupKeys(
        _ keys: [String],
        in index: [String: MediaIndexEntry],
        nowEpoch: Int64,
        touchThresholdSec: Int64
    ) -> LookupScanResult {
        var staleKeys: [String] = []
        for key in keys {
            guard let stored = index[key] else { continue }
            if let r = resolveCanonical(for: stored.path), let canonical = r.canonicalRelative,
               (Self.statStamp(forPath: r.absPath)?.size ?? 0) > 0
            {
                let needsTouch = stored.lastAccessedAt <= 0 || (nowEpoch - stored.lastAccessedAt) >= touchThresholdSec
                return LookupScanResult(
                    found: canonical,
                    touchedKey: needsTouch ? key : nil,
                    staleKeys: staleKeys
                )
            }
            staleKeys.append(key)
        }
        return LookupScanResult(found: nil, touchedKey: nil, staleKeys: staleKeys)
    }

    private static func hasPendingMediaIndexMutations(forPath path: String) -> Bool {
        mediaIndexCacheLock.withLock {
            guard let pending = pendingMediaIndexMutations[path] else { return false }
            return !pending.touches.isEmpty || !pending.removals.isEmpty
        }
    }

    private static func snapshotPendingMediaIndexMutations(forPath path: String) -> (touches: [String: Int64], removals: Set<String>) {
        mediaIndexCacheLock.withLock {
            guard let pending = pendingMediaIndexMutations[path] else { return ([:], []) }
            return (pending.touches, pending.removals)
        }
    }

    private static func clearPendingMediaIndexMutations(forPath path: String) {
        let workItemToCancel: DispatchWorkItem? = mediaIndexCacheLock.withLock {
            pendingMediaIndexMutations.removeValue(forKey: path)?.workItem
        }
        workItemToCancel?.cancel()
    }

    private static func drainPendingMediaIndexMutations(
        forPath path: String,
        expectedGeneration: UInt64? = nil
    ) -> (touches: [String: Int64], removals: Set<String>)? {
        let drained: (touches: [String: Int64], removals: Set<String>, workItem: DispatchWorkItem?)? = mediaIndexCacheLock.withLock {
            guard let pending = pendingMediaIndexMutations[path] else { return nil }
            if let expectedGeneration, pending.generation != expectedGeneration {
                return nil
            }
            pendingMediaIndexMutations.removeValue(forKey: path)
            return (pending.touches, pending.removals, pending.workItem)
        }
        guard let drained else { return nil }
        drained.workItem?.cancel()
        guard !drained.touches.isEmpty || !drained.removals.isEmpty else { return nil }
        return (drained.touches, drained.removals)
    }

    private func recordPendingMediaIndexMutations(
        touchedKey: String?,
        nowEpoch: Int64,
        staleKeys: [String]
    ) {
        let path = mediaIndexURL.path
        let storeCopy = self
        let scheduledWorkItem: DispatchWorkItem? = Self.mediaIndexCacheLock.withLock {
            var pending: PendingMediaIndexMutations
            if let existing = Self.pendingMediaIndexMutations[path] {
                pending = existing
            } else {
                Self.pendingMutationGeneration &+= 1
                pending = PendingMediaIndexMutations(generation: Self.pendingMutationGeneration)
            }
            var cached = Self.mediaIndexCache[path]
            var cacheModified = false

            if let touchedKey {
                let updatedEpoch = max(pending.touches[touchedKey] ?? 0, nowEpoch)
                pending.touches[touchedKey] = updatedEpoch
                pending.removals.remove(touchedKey)
                if var entry = cached?.index[touchedKey], updatedEpoch > entry.lastAccessedAt {
                    entry.lastAccessedAt = updatedEpoch
                    cached?.index[touchedKey] = entry
                    cacheModified = true
                }
            }

            for staleKey in staleKeys {
                pending.removals.insert(staleKey)
                pending.touches.removeValue(forKey: staleKey)
                if cached?.index.removeValue(forKey: staleKey) != nil {
                    cacheModified = true
                }
            }

            if cacheModified, let cached {
                Self.mediaIndexCache[path] = cached
            }

            guard !pending.touches.isEmpty || !pending.removals.isEmpty else {
                Self.pendingMediaIndexMutations[path] = pending
                return nil
            }

            if pending.workItem == nil {
                let generation = pending.generation
                let workItem = DispatchWorkItem {
                    storeCopy.flushPendingMediaIndexMutations(expectedGeneration: generation)
                }
                pending.workItem = workItem
                Self.pendingMediaIndexMutations[path] = pending
                return workItem
            }

            Self.pendingMediaIndexMutations[path] = pending
            return nil
        }

        if let scheduledWorkItem {
            Self.mediaIndexFlushQueue.asyncAfter(
                deadline: .now() + Self.pendingTouchFlushDelay,
                execute: scheduledWorkItem
            )
        }
    }

    private func applyPendingMutationsUnlocked(
        _ pending: (touches: [String: Int64], removals: Set<String>),
        to index: inout [String: MediaIndexEntry]
    ) -> Bool {
        var mutated = false
        for (key, touchedEpoch) in pending.touches {
            guard var entry = index[key] else { continue }
            if touchedEpoch > entry.lastAccessedAt {
                entry.lastAccessedAt = touchedEpoch
                index[key] = entry
                mutated = true
            }
        }
        for key in pending.removals {
            if pending.touches[key] != nil { continue }
            guard let entry = index[key] else { continue }
            let isStillValid: Bool
            if let r = resolveCanonical(for: entry.path),
               r.canonicalRelative != nil,
               (Self.statStamp(forPath: r.absPath)?.size ?? 0) > 0
            {
                isStillValid = true
            } else {
                isStillValid = false
            }
            if !isStillValid {
                index.removeValue(forKey: key)
                mutated = true
            }
        }
        return mutated
    }

    private func flushPendingMediaIndexMutations(expectedGeneration: UInt64) {
        let path = mediaIndexURL.path
        let shouldAttempt: Bool = Self.mediaIndexCacheLock.withLock {
            guard let pending = Self.pendingMediaIndexMutations[path],
                  pending.generation == expectedGeneration
            else { return false }
            return !pending.touches.isEmpty || !pending.removals.isEmpty
        }
        guard shouldAttempt else { return }
        guard Self.mediaIndexFileExists(atPath: path) else {
            _ = Self.drainPendingMediaIndexMutations(forPath: path, expectedGeneration: expectedGeneration)
            return
        }
        do {
            try withMediaIndexLock(shared: false) {
                let stillPending: Bool = Self.mediaIndexCacheLock.withLock {
                    guard let pending = Self.pendingMediaIndexMutations[path],
                          pending.generation == expectedGeneration
                    else { return false }
                    return !pending.touches.isEmpty || !pending.removals.isEmpty
                }
                guard stillPending else { return }
                switch loadMediaIndexUnlocked(isExclusive: false, bypassCache: true) {
                case .loaded(var index):
                    guard let pending = Self.drainPendingMediaIndexMutations(
                        forPath: path,
                        expectedGeneration: expectedGeneration
                    ) else { return }
                    if applyPendingMutationsUnlocked(pending, to: &index) {
                        do {
                            try saveMediaIndexUnlocked(index)
                        } catch {
                            ObsLog.attachments.error("Failed saving updated media index: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                case .missing, .corrupted:
                    _ = Self.drainPendingMediaIndexMutations(forPath: path, expectedGeneration: expectedGeneration)
                }
            }
        } catch {
            _ = Self.drainPendingMediaIndexMutations(forPath: path, expectedGeneration: expectedGeneration)
            ObsLog.attachments.error("Deferred media index flush lock failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func cachedRelativePath(forRemoteURL urlString: String) -> String? {
        cachedRelativePath(forRemoteURL: urlString, now: Date(), touchThreshold: 3600)
    }

    public func cachedRelativePath(forRemoteURL urlString: String, now: Date, touchThreshold: TimeInterval = 3600) -> String? {
        guard Self.canonicalRemoteURLKey(urlString) != nil else { return nil }
        guard Self.mediaIndexFileExists(atPath: mediaIndexURL.path) else { return nil }
        let keys = Self.remoteURLVariants(for: urlString)
        guard !keys.isEmpty else { return nil }
        let nowEpoch = max(1, Int64(now.timeIntervalSince1970))
        let thresholdSec = max(0, Int64(touchThreshold))
        do {
            return try withMediaIndexLock(shared: true) { () -> String? in
                switch loadMediaIndexUnlocked(isExclusive: false) {
                case .loaded(let index):
                    guard !index.isEmpty else { return nil }
                    let scan = scanLookupKeys(keys, in: index, nowEpoch: nowEpoch, touchThresholdSec: thresholdSec)
                    if scan.touchedKey != nil || !scan.staleKeys.isEmpty {
                        recordPendingMediaIndexMutations(
                            touchedKey: scan.touchedKey,
                            nowEpoch: nowEpoch,
                            staleKeys: scan.staleKeys
                        )
                    }
                    return scan.found
                case .missing:
                    return nil
                case .corrupted:
                    Self.clearPendingMediaIndexMutations(forPath: mediaIndexURL.path)
                    return nil
                }
            }
        } catch {
            ObsLog.attachments.error("cachedRelativePath shared lock failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    public func cachedMediaLastAccessedAt(forRemoteURL urlString: String) -> Date? {
        guard Self.mediaIndexFileExists(atPath: mediaIndexURL.path) else { return nil }
        let keys = Self.remoteURLVariants(for: urlString)
        guard !keys.isEmpty else { return nil }
        return (try? withMediaIndexLock(shared: true) { () -> Date? in
            guard case .loaded(let index) = loadMediaIndexUnlocked(isExclusive: false) else { return nil }
            let pending = Self.snapshotPendingMediaIndexMutations(forPath: mediaIndexURL.path)
            for key in keys {
                if pending.removals.contains(key) { continue }
                guard let entry = index[key] else { continue }
                let merged = max(entry.lastAccessedAt, pending.touches[key] ?? 0)
                if merged > 0 {
                    return Date(timeIntervalSince1970: TimeInterval(merged))
                }
            }
            return nil
        }) ?? nil
    }

    public func recordCachedMedia(remoteURL urlString: String, relativePath: String) throws {
        try recordCachedMedia(remoteURL: urlString, relativePath: relativePath, now: Date())
    }

    public func recordCachedMedia(remoteURL urlString: String, relativePath: String, now: Date) throws {
        let key = try requireRemoteKey(urlString)
        guard let canonical = resolveCanonical(for: relativePath)?.canonicalRelative else {
            throw AttachmentStoreError.invalidPath(relativePath)
        }
        try withMediaIndexLock(createDirectory: true) {
            try recordCachedMediaUnlocked(key: key, canonicalRelativePath: canonical, now: now)
        }
    }

    public func protectedRelativePaths() -> Set<String> {
        guard Self.mediaIndexFileExists(atPath: mediaIndexURL.path) else { return [] }
        do {
            return try withMediaIndexLock(shared: true) { protectedRelativePathsUnlocked().paths }
        } catch {
            ObsLog.attachments.error("protectedRelativePaths lock failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func recordCachedMediaUnlocked(key: String, canonicalRelativePath canonical: String, now: Date = Date()) throws {
        let path = mediaIndexURL.path
        let hasPending = Self.hasPendingMediaIndexMutations(forPath: path)
        var index: [String: MediaIndexEntry]
        var pendingMutated = false
        switch loadMediaIndexUnlocked(isExclusive: true, bypassCache: hasPending) {
        case .loaded(let existing):
            index = existing
            if let pending = Self.drainPendingMediaIndexMutations(forPath: path) {
                pendingMutated = applyPendingMutationsUnlocked(pending, to: &index)
            }
        case .missing:
            Self.clearPendingMediaIndexMutations(forPath: path)
            index = [:]
        case .corrupted(let reason, let backupPath):
            Self.clearPendingMediaIndexMutations(forPath: path)
            guard backupPath != nil else {
                throw AttachmentStoreError.corruptedIndex(path: path, backupPath: nil, underlying: reason)
            }
            index = [:]
        }
        let nowEpoch = max(1, Int64(now.timeIntervalSince1970))
        let entryNeedsWrite: Bool
        if let existing = index[key], existing.path == canonical,
           existing.lastAccessedAt > 0, abs(nowEpoch - existing.lastAccessedAt) < 3600
        {
            entryNeedsWrite = false
        } else {
            index[key] = MediaIndexEntry(path: canonical, lastAccessedAt: nowEpoch)
            entryNeedsWrite = true
        }
        if entryNeedsWrite || pendingMutated {
            try saveMediaIndexUnlocked(index)
        }
    }

    private func protectedRelativePathsUnlocked(resolvedRootPrefix: String? = nil) -> (paths: Set<String>, indexCorrupted: Bool) {
        let index: [String: MediaIndexEntry]
        switch loadMediaIndexUnlocked(isExclusive: false) {
        case .loaded(let loaded):
            index = loaded
        case .missing:
            return ([], false)
        case .corrupted:
            return ([], true)
        }
        guard !index.isEmpty else { return ([], false) }
        let rootPrefix = resolvedRootPrefix ?? resolvedAttachmentsRootPrefix
        let paths = Set(index.values.compactMap { entry -> String? in
            guard let r = resolveCanonical(for: entry.path, resolvedRootPrefix: rootPrefix),
                  let canonical = r.canonicalRelative,
                  (Self.statStamp(forPath: r.absPath)?.size ?? 0) > 0
            else { return nil }
            return canonical
        })
        return (paths, false)
    }

    private static func mediaIndexFileExists(atPath path: String) -> Bool {
        var st = Darwin.stat()
        return stat(path, &st) == 0
    }

    private static func statStamp(forPath path: String) -> MediaIndexStatStamp? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return MediaIndexStatStamp(
            dev: st.st_dev, ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: Int64(st.st_size)
        )
    }

    private static func storeCachedMediaIndex(_ index: [String: MediaIndexEntry], stamp: MediaIndexStatStamp, path: String) {
        mediaIndexCacheLock.withLock {
            if mediaIndexCache.count >= 32 { mediaIndexCache.removeAll(keepingCapacity: true) }
            mediaIndexCache[path] = (stamp, index)
        }
    }

    private func backupCorruptMediaIndexUnlocked(stamp: MediaIndexStatStamp, isExclusive: Bool, reason: String) -> String? {
        Self.corruptBackupLock.withLock {
            let path = mediaIndexURL.path
            let existingBackup = Self.mediaIndexCacheLock.withLock { Self.backedUpCorruptStamps[path] }
            if let existing = existingBackup, existing.stamp == stamp,
               FileManager.default.fileExists(atPath: existing.backupPath)
            {
                if isExclusive {
                    do {
                        try FileManager.default.removeItem(at: mediaIndexURL)
                    } catch {
                        ObsLog.attachments.warning("Failed removing already-backed-up corrupt index \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
                return existing.backupPath
            }
            let ts = Int64(Date().timeIntervalSince1970)
            var backupURL = attachmentsDirectoryURL.appendingPathComponent("media_url_index.json.corrupt.\(ts)", isDirectory: false)
            let fm = FileManager.default
            if fm.fileExists(atPath: backupURL.path) {
                let suffix = UUID().uuidString.prefix(8).lowercased()
                backupURL = attachmentsDirectoryURL.appendingPathComponent("media_url_index.json.corrupt.\(ts).\(suffix)", isDirectory: false)
            }
            do {
                if isExclusive {
                    try fm.moveItem(at: mediaIndexURL, to: backupURL)
                } else {
                    try fm.copyItem(at: mediaIndexURL, to: backupURL)
                }
                Self.mediaIndexCacheLock.withLock {
                    if Self.backedUpCorruptStamps.count >= 32 { Self.backedUpCorruptStamps.removeAll(keepingCapacity: true) }
                    Self.backedUpCorruptStamps[path] = (stamp, backupURL.path)
                }
                ObsLog.attachments.error("Corrupted media_url_index.json at \(path, privacy: .public) (\(reason, privacy: .public)); backed up to \(backupURL.path, privacy: .public)")
                return backupURL.path
            } catch {
                ObsLog.attachments.error("Corrupted media_url_index.json at \(path, privacy: .public) (\(reason, privacy: .public)) AND backup failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    private func loadMediaIndexUnlocked(isExclusive: Bool, bypassCache: Bool = false) -> MediaIndexLoadResult {
        let path = mediaIndexURL.path
        var st = Darwin.stat()
        if stat(path, &st) != 0 {
            let err = errno
            Self.mediaIndexCacheLock.withLock { _ = Self.mediaIndexCache.removeValue(forKey: path) }
            if err == ENOENT { return .missing }
            let reason = "stat failed with errno=\(err) (\(String(cString: strerror(err))))"
            ObsLog.attachments.error("Failed stat on media_url_index.json at \(path, privacy: .public): \(reason, privacy: .public)")
            return .corrupted(reason: reason, backupPath: nil)
        }
        let stamp = MediaIndexStatStamp(
            dev: st.st_dev, ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: Int64(st.st_size)
        )
        if !bypassCache {
            let cachedIndex: [String: MediaIndexEntry]? = Self.mediaIndexCacheLock.withLock {
                guard let cached = Self.mediaIndexCache[path], cached.stamp == stamp else { return nil }
                return cached.index
            }
            if let cachedIndex {
                return .loaded(cachedIndex)
            }
        }
        let data: Data
        do {
            data = try Data(contentsOf: mediaIndexURL)
        } catch {
            Self.mediaIndexCacheLock.withLock { _ = Self.mediaIndexCache.removeValue(forKey: path) }
            let reason = "read failed: \(error.localizedDescription)"
            let backup = backupCorruptMediaIndexUnlocked(stamp: stamp, isExclusive: isExclusive, reason: reason)
            return .corrupted(reason: reason, backupPath: backup)
        }
        guard !data.isEmpty else {
            Self.mediaIndexCacheLock.withLock { _ = Self.mediaIndexCache.removeValue(forKey: path) }
            let reason = "empty file (0 bytes)"
            let backup = backupCorruptMediaIndexUnlocked(stamp: stamp, isExclusive: isExclusive, reason: reason)
            return .corrupted(reason: reason, backupPath: backup)
        }
        do {
            let decoded = try LenientJSON.decoder.decode([String: MediaIndexEntry].self, from: data)
            Self.storeCachedMediaIndex(decoded, stamp: stamp, path: path)
            return .loaded(decoded)
        } catch {
            Self.mediaIndexCacheLock.withLock { _ = Self.mediaIndexCache.removeValue(forKey: path) }
            let reason = "JSON decode failed: \(error.localizedDescription)"
            let backup = backupCorruptMediaIndexUnlocked(stamp: stamp, isExclusive: isExclusive, reason: reason)
            return .corrupted(reason: reason, backupPath: backup)
        }
    }

    private func saveMediaIndexUnlocked(_ index: [String: MediaIndexEntry]) throws {
        let fm = FileManager.default
        let tempURL = attachmentsDirectoryURL.appendingPathComponent(".media_url_index-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try fm.createDirectory(at: attachmentsDirectoryURL, withIntermediateDirectories: true)
            try LenientJSON.sortedEncoder.encode(index).write(to: tempURL)
            try Self.moveOrReplace(tempURL, to: mediaIndexURL, fileManager: fm)
            let path = mediaIndexURL.path
            if let stamp = Self.statStamp(forPath: path) {
                Self.storeCachedMediaIndex(index, stamp: stamp, path: path)
            } else {
                Self.mediaIndexCacheLock.withLock { _ = Self.mediaIndexCache.removeValue(forKey: path) }
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            ObsLog.attachments.error("Failed saving media_url_index.json at \(mediaIndexURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw AttachmentStoreError.writeFailed(path: mediaIndexURL.path, underlying: error.localizedDescription)
        }
    }

    private static let staticMediaExtensions: Set<String> = [
        ".mp3", ".m4a", ".wav", ".aac", ".ogg", ".webm", ".mp4",
        ".png", ".jpg", ".jpeg", ".webp", ".gif", ".svg", ".bmp",
    ]
    private static let volatileSignedQueryKeys: Set<String> = [
        "expires", "expire", "signature", "sig", "sign", "ossaccesskeyid", "accesskeyid",
        "security-token", "security_token", "auth_key", "auth", "token", "access_token",
        "e", "t", "_t", "ts", "timestamp", "nonce", "rnd", "_", "spm", "from", "ref",
        "v", "ver", "version", "policy", "key-pair-id", "response-content-disposition",
        "x-oss-signature", "x-oss-expires", "x-oss-access-key-id", "x-oss-security-token",
        "x-oss-credential", "x-oss-date", "x-oss-signature-version", "x-oss-additional-headers",
        "q-sign-algorithm", "q-ak", "q-sign-time", "q-key-time", "q-header-list", "q-url-param-list", "q-signature",
    ]
    private static let ieltsRecordTokenRegex = DataDomainUtil.rx(#"ieltsrecord_\d{10,}"#, [.caseInsensitive])

    private static func legacyRemoteURLKey(_ raw: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return nil }
        if var comps = URLComponents(string: trimmed) {
            comps.scheme = comps.scheme?.lowercased()
            comps.host = comps.host?.lowercased()
            if let normalized = comps.string, !normalized.isEmpty { return normalized }
        }
        return trimmed
    }

    public static func canonicalRemoteURLKey(_ raw: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return nil }
        if var comps = URLComponents(string: trimmed) {
            comps.fragment = nil
            if let scheme = comps.scheme?.lowercased() {
                comps.scheme = scheme
                if (scheme == "https" && comps.port == 443) || (scheme == "http" && comps.port == 80) { comps.port = nil }
            }
            comps.host = comps.host?.lowercased()
            var path = comps.path
            while path.contains("//") { path = path.replacingOccurrences(of: "//", with: "/") }
            comps.path = path
            let lowerPath = path.lowercased()
            let hasStaticMediaExt = staticMediaExtensions.contains { lowerPath.hasSuffix($0) }
            let hasRecordToken = DataDomainUtil.firstMatch(ieltsRecordTokenRegex, in: lowerPath) != nil
            if hasStaticMediaExt || hasRecordToken {
                comps.queryItems = nil
                comps.query = nil
            } else if let items = comps.queryItems, !items.isEmpty {
                let kept: [URLQueryItem] = items.compactMap { item in
                    let k = item.name.trimmed.lowercased()
                    guard !k.isEmpty, !k.hasPrefix("x-amz-"), !k.hasPrefix("x-oss-"), !k.hasPrefix("utm_"),
                          !volatileSignedQueryKeys.contains(k)
                    else { return nil }
                    return URLQueryItem(name: k, value: item.value?.trimmed)
                }.sorted { lhs, rhs in
                    lhs.name != rhs.name ? lhs.name < rhs.name : (lhs.value ?? "") < (rhs.value ?? "")
                }
                comps.queryItems = kept.isEmpty ? nil : kept
            }
            if let normalized = comps.string, !normalized.isEmpty { return normalized }
        }
        return trimmed
    }

    private static func canonicalResolvedPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().path
        }
        var current = standardized
        var trailingComponents: [String] = []
        while current.path != "/" && !fm.fileExists(atPath: current.path) {
            trailingComponents.append(current.lastPathComponent)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath()
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private func resolveCanonical(
        for relativePath: String, resolvedRootPrefix: String? = nil
    ) -> (absPath: String, canonicalRelative: String?)? {
        guard let trimmed = DataDomainUtil.nonEmpty(relativePath) else { return nil }
        if DataDomainUtil.isRemoteURL(trimmed) || trimmed.lowercased().hasPrefix("file://") { return nil }
        let normalized = trimmed.utf8.contains(0x5C) ? trimmed.replacingOccurrences(of: "\\", with: "/") : trimmed
        if normalized.hasPrefix("~") { return nil }
        if normalized.contains("..") && normalized.split(separator: "/").contains("..") { return nil }
        let candidate: URL
        if normalized.hasPrefix("/") {
            candidate = URL(fileURLWithPath: normalized).standardizedFileURL
        } else {
            let stripped = Self.stripDataPrefix(normalized)
            if stripped == "attachments" {
                candidate = attachmentsDirectoryURL.standardizedFileURL
            } else if stripped.hasPrefix("attachments/") {
                candidate = attachmentsDirectoryURL
                    .appendingPathComponent(String(stripped.dropFirst("attachments/".count)))
                    .standardizedFileURL
            } else {
                candidate = baseDirectoryURL.appendingPathComponent(stripped).standardizedFileURL
            }
        }
        let rootPrefix = resolvedRootPrefix ?? resolvedAttachmentsRootPrefix
        let candidatePath = Self.canonicalResolvedPath(candidate)
        let requiredPrefix = rootPrefix == "/" ? "/" : (rootPrefix + "/")
        guard candidatePath.hasPrefix(requiredPrefix) else { return nil }
        let suffix = candidatePath.dropFirst(requiredPrefix.count)
        guard !suffix.isEmpty else { return nil }
        return (candidatePath, "attachments/\(suffix)")
    }

    public func resolveAbsoluteURL(forRelativePath relativePath: String) -> URL? {
        resolveCanonical(for: relativePath).map { URL(fileURLWithPath: $0.absPath) }
    }

    public func fileSizeBytes(forRelativePath relativePath: String) -> Int64? {
        guard let r = resolveCanonical(for: relativePath), let stamp = Self.statStamp(forPath: r.absPath) else { return nil }
        return stamp.size
    }

    public func existingFileURL(forRelativePath relativePath: String) -> URL? {
        guard let r = resolveCanonical(for: relativePath),
              let stamp = Self.statStamp(forPath: r.absPath), stamp.size > 0
        else { return nil }
        return URL(fileURLWithPath: r.absPath)
    }

    @discardableResult
    public func pruneOrphanAttachments(
        referencedPaths: Set<String>,
        referencedRemoteURLs: Set<String>? = nil,
        minimumAgeSeconds: TimeInterval = 60,
        stalePrefetchTTL: TimeInterval = AttachmentStore.defaultStalePrefetchTTL,
        now: Date = Date(),
        shouldContinue: () -> Bool = { true }
    ) -> Int {
        guard shouldContinue() else { return 0 }
        let rootPrefix = resolvedAttachmentsRootPrefix
        var canonicalExplicitPaths = Set<String>()
        for raw in referencedPaths {
            if let c = resolveCanonical(for: raw, resolvedRootPrefix: rootPrefix)?.canonicalRelative {
                canonicalExplicitPaths.insert(c)
            }
        }
        var canonicalReferenced: Set<String>
        if Self.mediaIndexFileExists(atPath: mediaIndexURL.path) {
            if let rawRemoteURLs = referencedRemoteURLs {
                var canonicalReferencedRemotes = Set<String>()
                for rawURL in rawRemoteURLs {
                    for variant in Self.remoteURLVariants(for: rawURL) {
                        canonicalReferencedRemotes.insert(variant)
                    }
                }
                do {
                    let result = try withMediaIndexLock(shared: false) { () -> (paths: Set<String>, aborted: Bool) in
                        guard shouldContinue() else { return ([], true) }
                        let indexPath = mediaIndexURL.path
                        let hasPending = Self.hasPendingMediaIndexMutations(forPath: indexPath)
                        switch loadMediaIndexUnlocked(isExclusive: false, bypassCache: hasPending) {
                        case .missing:
                            Self.clearPendingMediaIndexMutations(forPath: indexPath)
                            return ([], false)
                        case .corrupted:
                            Self.clearPendingMediaIndexMutations(forPath: indexPath)
                            ObsLog.attachments.error("Aborting orphan attachment prune because media_url_index.json is corrupted.")
                            return ([], true)
                        case .loaded(var index):
                            var mutated = false
                            if let pending = Self.drainPendingMediaIndexMutations(forPath: indexPath) {
                                if applyPendingMutationsUnlocked(pending, to: &index) {
                                    mutated = true
                                }
                            }
                            let nowEpoch = now.timeIntervalSince1970
                            for key in Array(index.keys) {
                                guard let entry = index[key] else { continue }
                                guard let r = resolveCanonical(for: entry.path, resolvedRootPrefix: rootPrefix),
                                      let canonical = r.canonicalRelative,
                                      let st = Self.statStamp(forPath: r.absPath), st.size > 0
                                else {
                                    index.removeValue(forKey: key)
                                    mutated = true
                                    continue
                                }
                                let isPathReferenced = canonicalExplicitPaths.contains(canonical)
                                let isRemoteReferenced = Self.remoteURLVariants(for: key).contains {
                                    canonicalReferencedRemotes.contains($0)
                                }
                                let lastAccessEpoch: TimeInterval = entry.lastAccessedAt > 0
                                    ? TimeInterval(entry.lastAccessedAt)
                                    : (TimeInterval(st.mtimeSec) + TimeInterval(st.mtimeNsec) / 1_000_000_000.0)
                                let isStale = stalePrefetchTTL >= 0 && (nowEpoch - lastAccessEpoch) >= stalePrefetchTTL
                                if !isPathReferenced && !isRemoteReferenced && isStale {
                                    index.removeValue(forKey: key)
                                    mutated = true
                                }
                            }
                            if mutated {
                                do {
                                    try saveMediaIndexUnlocked(index)
                                } catch {
                                    ObsLog.attachments.error("Aborting orphan prune: failed persisting evicted media index: \(error.localizedDescription, privacy: .public)")
                                    return ([], true)
                                }
                            }
                            let remainingProtected = Set(index.values.compactMap { entry -> String? in
                                guard let r = resolveCanonical(for: entry.path, resolvedRootPrefix: rootPrefix),
                                      let canonical = r.canonicalRelative,
                                      (Self.statStamp(forPath: r.absPath)?.size ?? 0) > 0
                                else { return nil }
                                return canonical
                            })
                            return (remainingProtected, false)
                        }
                    }
                    if result.aborted { return 0 }
                    canonicalReferenced = result.paths
                } catch {
                    ObsLog.attachments.error("Aborting orphan attachment prune due to lock failure: \(error.localizedDescription, privacy: .public)")
                    return 0
                }
            } else {
                do {
                    let protected = try withMediaIndexLock(shared: true) {
                        protectedRelativePathsUnlocked(resolvedRootPrefix: rootPrefix)
                    }
                    if protected.indexCorrupted {
                        ObsLog.attachments.error("Aborting orphan attachment prune because media_url_index.json is corrupted.")
                        return 0
                    }
                    canonicalReferenced = protected.paths
                } catch {
                    ObsLog.attachments.error("Aborting orphan attachment prune due to lock failure: \(error.localizedDescription, privacy: .public)")
                    return 0
                }
            }
        } else {
            canonicalReferenced = []
        }
        canonicalReferenced.formUnion(canonicalExplicitPaths)

        let fm = FileManager.default
        let keySet: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let keys = Array(keySet)
        let staleTempAge = max(minimumAgeSeconds, 3600)

        var candidates: [(fileURL: URL, relativePath: String)] = []
        for kind in AttachmentKind.allCases {
            guard shouldContinue() else { return 0 }
            let dir = directoryURL(for: kind)
            let files: [URL]
            do {
                files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)
            } catch let nsError as NSError where nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoSuchFile.rawValue {
                continue
            } catch {
                ObsLog.attachments.warning("Failed listing attachment directory \(dir.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            for fileURL in files {
                let rv = try? fileURL.resourceValues(forKeys: keySet)
                guard rv?.isRegularFile == true else { continue }
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || name.hasSuffix(".tmp") {
                    continue
                }
                let rel = "attachments/\(kind.subdirectoryName)/\(name)"
                if canonicalReferenced.contains(rel) { continue }
                if minimumAgeSeconds > 0, let mtime = rv?.contentModificationDate,
                   now.timeIntervalSince(mtime) < minimumAgeSeconds { continue }
                candidates.append((fileURL: fileURL, relativePath: rel))
            }
        }

        var deletedCount = 0
        if !candidates.isEmpty {
            let chunkSize = 64
            let nowEpoch = now.timeIntervalSince1970
            var offset = 0
            while offset < candidates.count {
                guard shouldContinue() else { return deletedCount }
                let end = min(offset + chunkSize, candidates.count)
                let chunk = candidates[offset..<end]
                offset = end

                var chunkDeleted: [(absPath: String, relativePath: String)] = []
                var aborted = false
                do {
                    try withMediaIndexLock(createDirectory: true, shared: false) {
                        let currentProtected = protectedRelativePathsUnlocked(resolvedRootPrefix: rootPrefix)
                        if currentProtected.indexCorrupted {
                            ObsLog.attachments.error("Aborting orphan attachment prune because media_url_index.json is corrupted.")
                            aborted = true
                            return
                        }
                        for candidate in chunk {
                            guard shouldContinue() else {
                                aborted = true
                                return
                            }
                            if currentProtected.paths.contains(candidate.relativePath) { continue }
                            if let st = Self.statStamp(forPath: candidate.fileURL.path) {
                                let age = nowEpoch - (TimeInterval(st.mtimeSec) + TimeInterval(st.mtimeNsec) / 1_000_000_000.0)
                                if minimumAgeSeconds > 0 ? (age < minimumAgeSeconds) : (age < 0) { continue }
                            }
                            do {
                                try fm.removeItem(at: candidate.fileURL)
                                chunkDeleted.append((absPath: candidate.fileURL.path, relativePath: candidate.relativePath))
                            } catch {
                                ObsLog.attachments.warning("Failed deleting orphan attachment \(candidate.fileURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                            }
                        }
                    }
                } catch {
                    ObsLog.attachments.error("Skipped deleting orphan chunk due to lock failure: \(error.localizedDescription, privacy: .public)")
                }

                for deleted in chunkDeleted {
                    deletedCount += 1
                    invalidateCachedImageKeys(forAbsolutePath: deleted.absPath, relativePath: deleted.relativePath)
                }
                if aborted {
                    return deletedCount
                }
            }
        }
        _ = sweepStaleTempFiles(olderThan: staleTempAge, now: now)
        return deletedCount
    }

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
        let workItemsToCancel: [DispatchWorkItem] = mediaIndexCacheLock.withLock {
            mediaIndexCache.removeAll(keepingCapacity: false)
            backedUpCorruptStamps.removeAll(keepingCapacity: false)
            pendingMutationGeneration &+= 1
            let items = pendingMediaIndexMutations.values.compactMap(\.workItem)
            pendingMediaIndexMutations.removeAll(keepingCapacity: false)
            return items
        }
        for item in workItemsToCancel {
            item.cancel()
        }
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
        guard let resolved = resolveCanonical(for: relativePath) else { return nil }
        if let canonical = resolved.canonicalRelative, canonical != relativePath, let hit = lookupRel(canonical) {
            return hit
        }
        return Self.cachedImage(atPath: resolved.absPath, maxPixelSize: maxPixelSize)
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
              let cgImage = fallback.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            ObsLog.attachments.warning("Failed to decode attachment image at \(path, privacy: .public)")
            return nil
        }
        let logical = (positive(fallback.size.width) != nil && positive(fallback.size.height) != nil) ? fallback.size : nil
        return make(cgImage, size: logical)
    }
    #endif
}
