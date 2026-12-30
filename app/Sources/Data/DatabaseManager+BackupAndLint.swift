import CryptoKit
import Darwin
import Foundation
import os
import SQLite3

public struct AttachmentManifestEntry: Codable, Equatable, Hashable, Sendable {
    public let relative_path: String
    public let size_bytes: Int64
    public let mtime_iso: String
    public let sha256: String

    public init(relative_path: String, size_bytes: Int64, mtime_iso: String, sha256: String) {
        self.relative_path = relative_path
        self.size_bytes = size_bytes
        self.mtime_iso = mtime_iso
        self.sha256 = sha256
    }
}

public struct AttachmentBackupManifest: Codable, Equatable, Hashable, Sendable {
    public let created_at: String
    public let database_path: String
    public let backup_path: String
    public let attachments_root: String
    public let file_count: Int
    public let total_bytes: Int64
    public let entries: [AttachmentManifestEntry]
    public let skipped_file_count: Int?
    public let skipped_files: [String]?

    public init(
        created_at: String,
        database_path: String,
        backup_path: String,
        attachments_root: String,
        file_count: Int,
        total_bytes: Int64,
        entries: [AttachmentManifestEntry],
        skipped_file_count: Int? = nil,
        skipped_files: [String]? = nil
    ) {
        self.created_at = created_at
        self.database_path = database_path
        self.backup_path = backup_path
        self.attachments_root = attachments_root
        self.file_count = file_count
        self.total_bytes = total_bytes
        self.entries = entries
        self.skipped_file_count = skipped_file_count
        self.skipped_files = skipped_files
    }
}

public struct DatabaseBackupSnapshotResult: Codable, Equatable, Hashable, Sendable {
    public let source_database_path: String
    public let backup_path: String
    public let manifest_path: String
    public let backup_size_bytes: Int64
    public let attachment_count: Int
    public let attachment_total_bytes: Int64
    public let pruned_old_backups: [String]
    public let created_at: String
}

public struct DatabaseBackupVerificationResult: Codable, Equatable, Hashable, Sendable {
    public let backup_path: String
    public let ok: Bool
    public let quick_check_ok: Bool
    public let quick_check_messages: [String]
    public let foreign_key_violations: Int
    public let user_version: Int64
    public let schema_version: String?
    public let table_count: Int
    public let missing_tables: [String]
    public let manifest_present: Bool
    public let manifest_valid: Bool
    public let errors: [String]
}

public struct AgyLintIssue: Codable, Equatable, Hashable, Sendable {
    public let severity: String
    public let table: String
    public let row_id: Int64
    public let field: String
    public let code: String
    public let message: String
}

public struct AgyLintReport: Codable, Equatable, Hashable, Sendable {
    public let database_path: String
    public let ok: Bool
    public let error_count: Int
    public let warning_count: Int
    public let checked_tables: [String]
    public let rows_scanned: [String: Int]
    public let issues: [AgyLintIssue]
}

extension DatabaseManager {
    internal static let canonicalBaseTableNames: [String] = [
        "settings", "practice_logs", "question_items", "practice_materials", "raw_captures",
        "writing_submissions", "speaking_sessions", "speaking_turns", "study_clips",
        "review_drills", "obs_sessions", "obs_ui_events", "obs_audio_play_spans",
        "obs_capture_runs", "obs_perf_samples",
    ]

    internal static let canonicalV14TableNames: [String] = [
        "obs_input_events", "obs_audio_events", "speaking_audio_takes",
    ]

    internal static let canonicalTableNames: [String] = canonicalBaseTableNames + canonicalV14TableNames

    internal static func requiredTableNames(forUserVersion userVersion: Int64) -> [String] {
        userVersion >= 1400 ? canonicalTableNames : canonicalBaseTableNames
    }

    public struct AttachmentHashCacheKey: Hashable, Sendable {
        public let path: String
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let sizeBytes: Int64

        public init(path: String, mtimeSec: Int, mtimeNsec: Int, sizeBytes: Int64) {
            self.path = path
            self.mtimeSec = mtimeSec
            self.mtimeNsec = mtimeNsec
            self.sizeBytes = sizeBytes
        }
    }

    public struct AttachmentHashCacheEntry: Sendable {
        public let digest: String
        public var lastUsedSeq: UInt64
    }

    public struct AttachmentHashCacheState: Sendable {
        public var entries: [AttachmentHashCacheKey: AttachmentHashCacheEntry] = [:]
        public var accessSequence: UInt64 = 0

        public init() {}

        public mutating func lookup(_ key: AttachmentHashCacheKey) -> String? {
            guard var item = entries[key] else { return nil }
            accessSequence &+= 1
            item.lastUsedSeq = accessSequence
            entries[key] = item
            return item.digest
        }

        public mutating func insertBatch(_ items: [(AttachmentHashCacheKey, String)], maxEntries: Int) {
            guard !items.isEmpty else { return }
            for (key, digest) in items {
                accessSequence &+= 1
                entries[key] = AttachmentHashCacheEntry(digest: digest, lastUsedSeq: accessSequence)
            }
            if entries.count > maxEntries {
                let targetCount = max(1, (maxEntries * 3) / 4)
                evictOldest(keeping: targetCount)
            }
        }

        public mutating func removeAll() {
            entries.removeAll(keepingCapacity: false)
            accessSequence = 0
        }

        private mutating func evictOldest(keeping targetCount: Int) {
            let excess = entries.count - targetCount
            guard excess > 0 else { return }
            let sortedByAge = entries.sorted { $0.value.lastUsedSeq < $1.value.lastUsedSeq }
            for (key, _) in sortedByAge.prefix(excess) {
                entries.removeValue(forKey: key)
            }
        }
    }

    internal struct PendingBackupSnapshot: Sendable {
        let createdAtISO: String
        let cleanPrefix: String
        let dbParentURL: URL
        let backupDirURL: URL
        let finalURL: URL
        let keepCount: Int
    }

    private struct AttachmentHashCandidate: Sendable {
        let fileURL: URL
        let resolvedPath: String
        let relPath: String
        let size: Int64
        let mtime: String
        let cacheKey: AttachmentHashCacheKey?
    }

    private enum AttachmentHashOutcome: Sendable {
        case hashed(entry: AttachmentManifestEntry, cacheKey: AttachmentHashCacheKey?)
        case failed(relPath: String, errorDescription: String)
    }

    public static let attachmentHashCacheMaxEntries = 4096
    public static let attachmentHashMaxWorkers = 4
    private static let attachmentHashCache = OSAllocatedUnfairLock<AttachmentHashCacheState>(
        initialState: AttachmentHashCacheState()
    )
    private static let attachmentHashQueue = DispatchQueue(
        label: "com.ieltsworkbench.backup.attachment-hash",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let attachmentHashWorkerSemaphore = DispatchSemaphore(value: attachmentHashMaxWorkers)

    public static func clearAttachmentHashCacheForTesting() {
        attachmentHashCache.withLock { $0.removeAll() }
    }

    public static func attachmentHashCacheCountForTesting() -> Int {
        attachmentHashCache.withLock { $0.entries.count }
    }

    public func acquireAllReadPoolSlotsForTesting(timeoutSeconds: Double = 2.0) -> Bool {
        guard !isInMemoryDatabase else { return true }
        let deadline = DispatchTime.now() + timeoutSeconds
        var acquired = 0
        for _ in 0..<Self.readPoolCapacity {
            if readSemaphore.wait(timeout: deadline) == .success {
                acquired += 1
            } else {
                break
            }
        }
        for _ in 0..<acquired {
            readSemaphore.signal()
        }
        return acquired == Self.readPoolCapacity
    }

    public static func attachmentsManifestPath(forBackup backupPath: String) -> String {
        backupPath + ".attachments_manifest.json"
    }

    public func createBackupSnapshot(
        toDirectory: String? = nil,
        prefix: String = "ielts-backup",
        keepCount: Int = 7
    ) throws -> DatabaseBackupSnapshotResult {
        try createBackupSnapshot(
            toDirectory: toDirectory,
            prefix: prefix,
            keepCount: keepCount,
            onBeforeBuildManifest: nil
        )
    }

    public func createBackupSnapshot(
        toDirectory: String? = nil,
        prefix: String = "ielts-backup",
        keepCount: Int = 7,
        onBeforeBuildManifest: (() -> Void)?
    ) throws -> DatabaseBackupSnapshotResult {
        if isInMemoryDatabase {
            throw DatabaseError.backupFailed(path: databasePath, message: "Cannot create file backup snapshot for an in-memory database.")
        }
        let pending = try performRead { conn in
            try createSQLiteBackupSnapshotUnlocked(from: conn, toDirectory: toDirectory, prefix: prefix, keepCount: keepCount)
        }
        return try finalizeBackupSnapshot(pending, onBeforeBuildManifest: onBeforeBuildManifest)
    }

    internal func createBackupSnapshotUnlocked(
        from srcConn: SQLiteConnection,
        toDirectory: String? = nil,
        prefix: String = "ielts-backup",
        keepCount: Int = 7
    ) throws -> DatabaseBackupSnapshotResult {
        let pending = try createSQLiteBackupSnapshotUnlocked(
            from: srcConn,
            toDirectory: toDirectory,
            prefix: prefix,
            keepCount: keepCount
        )
        return try finalizeBackupSnapshot(pending)
    }

    internal func createSQLiteBackupSnapshotUnlocked(
        from srcConn: SQLiteConnection,
        toDirectory: String? = nil,
        prefix: String = "ielts-backup",
        keepCount: Int = 7
    ) throws -> PendingBackupSnapshot {
        let fm = FileManager.default
        let cleanPrefix = Self.sanitizeBackupPrefix(prefix)
        let dbParentURL = URL(filePath: databasePath, directoryHint: .notDirectory).standardizedFileURL.deletingLastPathComponent()
        let backupDirURL: URL = {
            if let custom = DataDomainUtil.nonEmpty(toDirectory) {
                return URL(filePath: (custom as NSString).expandingTildeInPath, directoryHint: .isDirectory).standardizedFileURL
            }
            return dbParentURL.appending(component: "backups", directoryHint: .isDirectory)
        }()
        try fm.createDirectory(at: backupDirURL, withIntermediateDirectories: true)

        let now = Date()
        let createdAtISO = ObsTimestamp.formatISO8601(now)
        let tsTag = Self.backupFilenameTimestamp(for: now)
        var finalURL = backupDirURL.appending(component: "\(cleanPrefix)-\(tsTag).db", directoryHint: .notDirectory)
        var suffixIdx = 1
        while fm.fileExists(atPath: finalURL.path(percentEncoded: false)) {
            finalURL = backupDirURL.appending(component: "\(cleanPrefix)-\(tsTag)-\(suffixIdx).db", directoryHint: .notDirectory)
            suffixIdx += 1
        }

        let tmpURL = backupDirURL.appending(component: ".\(finalURL.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp", directoryHint: .notDirectory)
        defer {
            try? fm.removeItem(at: tmpURL)
            try? fm.removeItem(atPath: tmpURL.path(percentEncoded: false) + "-wal")
            try? fm.removeItem(atPath: tmpURL.path(percentEncoded: false) + "-shm")
        }

        try Self.runOnlineSQLiteBackup(from: srcConn.handle, toPath: tmpURL.path(percentEncoded: false))
        if rename(tmpURL.path(percentEncoded: false), finalURL.path(percentEncoded: false)) != 0 {
            let err = errno
            throw DatabaseError.backupFailed(
                path: finalURL.path(percentEncoded: false),
                message: "Atomic rename into backup path failed (errno=\(err): \(String(cString: strerror(err))))."
            )
        }

        return PendingBackupSnapshot(
            createdAtISO: createdAtISO,
            cleanPrefix: cleanPrefix,
            dbParentURL: dbParentURL,
            backupDirURL: backupDirURL,
            finalURL: finalURL,
            keepCount: keepCount
        )
    }

    internal func finalizeBackupSnapshot(
        _ pending: PendingBackupSnapshot,
        onBeforeBuildManifest: (() -> Void)? = nil
    ) throws -> DatabaseBackupSnapshotResult {
        onBeforeBuildManifest?()
        let fm = FileManager.default
        let manifest = Self.buildAttachmentsManifest(
            createdAt: pending.createdAtISO,
            databasePath: databasePath,
            backupPath: pending.finalURL.path(percentEncoded: false),
            dbParentURL: pending.dbParentURL,
            attachmentsRootURL: attachmentStore.attachmentsDirectoryURL,
            onError: { code, message in
                self.notifyDatabaseErrorCallback(code: code, message: message)
            }
        )
        let manifestPath = Self.attachmentsManifestPath(forBackup: pending.finalURL.path(percentEncoded: false))
        let manifestTmpPath = manifestPath + ".\(getpid()).tmp"
        defer { try? fm.removeItem(atPath: manifestTmpPath) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: URL(filePath: manifestTmpPath, directoryHint: .notDirectory), options: [.atomic])
        if rename(manifestTmpPath, manifestPath) != 0 {
            let err = errno
            throw DatabaseError.backupFailed(
                path: manifestPath,
                message: "Atomic rename for attachments manifest failed (errno=\(err): \(String(cString: strerror(err))))."
            )
        }

        var backupStat = Darwin.stat()
        let backupBytes: Int64 = stat(pending.finalURL.path(percentEncoded: false), &backupStat) == 0 ? Int64(backupStat.st_size) : 0
        let pruned = Self.pruneOldBackups(in: pending.backupDirURL, prefix: pending.cleanPrefix, keepCount: pending.keepCount) { code, message in
            self.notifyDatabaseErrorCallback(code: code, message: message)
        }

        return DatabaseBackupSnapshotResult(
            source_database_path: databasePath,
            backup_path: pending.finalURL.path(percentEncoded: false),
            manifest_path: manifestPath,
            backup_size_bytes: backupBytes,
            attachment_count: manifest.file_count,
            attachment_total_bytes: manifest.total_bytes,
            pruned_old_backups: pruned,
            created_at: pending.createdAtISO
        )
    }

    public func verifyBackupSnapshot(at backupPath: String) throws -> DatabaseBackupVerificationResult {
        try Self.verifyBackupSnapshot(at: backupPath)
    }

    public static func verifyBackupSnapshot(at backupPath: String) throws -> DatabaseBackupVerificationResult {
        let expanded = (backupPath.trimmed as NSString).expandingTildeInPath
        let stdPath = URL(filePath: expanded, directoryHint: .notDirectory).standardizedFileURL.path(percentEncoded: false)
        var st = Darwin.stat()
        guard stat(stdPath, &st) == 0 else {
            throw DatabaseError.backupFailed(path: stdPath, message: "Backup file does not exist or is unreadable.")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DatabaseError.backupFailed(path: stdPath, message: "Backup path is not a regular file.")
        }

        var errors: [String] = []
        var handle: OpaquePointer?
        var rc = sqlite3_open_v2(stdPath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        if rc != SQLITE_OK || handle == nil {
            if let h = handle { sqlite3_close_v2(h); handle = nil }
            let uri = URL(filePath: stdPath, directoryHint: .notDirectory).standardizedFileURL.absoluteString + "?mode=ro&immutable=1"
            rc = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
        }
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 rc=\(rc)"
            if let h = handle { sqlite3_close_v2(h) }
            return DatabaseBackupVerificationResult(
                backup_path: stdPath, ok: false, quick_check_ok: false, quick_check_messages: [msg],
                foreign_key_violations: 0, user_version: 0, schema_version: nil,
                table_count: 0, missing_tables: canonicalTableNames,
                manifest_present: false, manifest_valid: false, errors: ["Failed to open backup SQLite file: \(msg)"]
            )
        }

        let conn = SQLiteConnection(handle: opened, isReadOnly: true, databasePath: stdPath, owner: nil)
        defer { conn.close() }
        _ = sqlite3_exec(opened, "PRAGMA busy_timeout = 5000; PRAGMA query_only = ON;", nil, nil, nil)

        var quickCheckMsgs: [String] = []
        var quickCheckOK = false
        do {
            quickCheckMsgs = try conn.queryRows("PRAGMA quick_check;", cacheable: false) { $0.str(0) }
            quickCheckOK = quickCheckMsgs.count == 1 && quickCheckMsgs[0].lowercased() == "ok"
            if !quickCheckOK { errors.append("PRAGMA quick_check failed: \(quickCheckMsgs.joined(separator: "; "))") }
        } catch {
            quickCheckMsgs = [error.localizedDescription]
            errors.append("PRAGMA quick_check error: \(error.localizedDescription)")
        }

        var fkViolations = 0
        do {
            try conn.forEachRow("PRAGMA foreign_key_check;", cacheable: false) { _ in fkViolations += 1 }
            if fkViolations > 0 { errors.append("Found \(fkViolations) foreign key violation(s).") }
        } catch {
            errors.append("PRAGMA foreign_key_check error: \(error.localizedDescription)")
        }

        let userVersion: Int64
        do {
            if let queriedVersion = try conn.queryInt64("PRAGMA user_version;", cacheable: false) {
                userVersion = queriedVersion
            } else {
                userVersion = 0
                errors.append("PRAGMA user_version returned no rows.")
            }
        } catch {
            userVersion = 0
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.database.error("Backup verification PRAGMA user_version error: \(detail, privacy: .public)")
            errors.append("PRAGMA user_version error: \(detail)")
        }
        if userVersion < minimumSupportedUserVersion || userVersion > currentUserVersion {
            errors.append("Unexpected user_version=\(userVersion) (supported range: \(minimumSupportedUserVersion)...\(currentUserVersion)).")
        }

        let tableNames: Set<String>
        do {
            tableNames = Set(try conn.queryRows(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%';",
                cacheable: false
            ) { $0.str(0) })
        } catch {
            tableNames = []
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.database.error("Backup verification sqlite_master table query error: \(detail, privacy: .public)")
            errors.append("Table listing query error: \(detail)")
        }
        let expectedTables = requiredTableNames(forUserVersion: userVersion)
        let missingTables = expectedTables.filter { !tableNames.contains($0) }
        if !missingTables.isEmpty {
            errors.append("Missing canonical tables: \(missingTables.joined(separator: ", ")).")
        }

        let schemaVersion: String?
        if tableNames.contains("settings") {
            do {
                schemaVersion = try conn.queryOne("SELECT value FROM settings WHERE key = 'schema_version' LIMIT 1;", cacheable: false) { $0.str(0) }
            } catch {
                schemaVersion = nil
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.database.error("Backup verification schema_version query error: \(detail, privacy: .public)")
                errors.append("schema_version query error: \(detail)")
            }
        } else {
            schemaVersion = nil
        }

        let manifestPath = attachmentsManifestPath(forBackup: stdPath)
        let manifestPresent = FileManager.default.fileExists(atPath: manifestPath)
        var manifestValid = false
        if manifestPresent {
            do {
                let data = try Data(contentsOf: URL(filePath: manifestPath, directoryHint: .notDirectory))
                let decoded = try JSONDecoder().decode(AttachmentBackupManifest.self, from: data)
                var manifestErrorCount = 0
                if decoded.file_count != decoded.entries.count {
                    manifestErrorCount += 1
                    errors.append("Attachments manifest file_count (\(decoded.file_count)) does not match entries count (\(decoded.entries.count)).")
                }
                if let skipped = decoded.skipped_file_count, skipped > 0 {
                    manifestErrorCount += skipped
                    errors.append("Attachments manifest recorded \(skipped) skipped unreadable attachment(s).")
                }
                var invalidChecksumPaths: [String] = []
                for entry in decoded.entries where !isValidSHA256Hex(entry.sha256) {
                    invalidChecksumPaths.append(ObsSanitizer.sanitizeText(entry.relative_path, maxLength: 120))
                }
                if !invalidChecksumPaths.isEmpty {
                    manifestErrorCount += invalidChecksumPaths.count
                    let sample = invalidChecksumPaths.prefix(5).joined(separator: ", ")
                    errors.append(
                        "Attachments manifest contains \(invalidChecksumPaths.count) entry/entries with invalid SHA-256 digest: \(sample)."
                    )
                }
                manifestValid = (manifestErrorCount == 0)
            } catch {
                errors.append("Attachments manifest is invalid JSON: \(error.localizedDescription)")
            }
        }

        let ok = quickCheckOK && fkViolations == 0 && missingTables.isEmpty
            && userVersion >= minimumSupportedUserVersion && userVersion <= currentUserVersion
            && (!manifestPresent || manifestValid) && errors.isEmpty

        return DatabaseBackupVerificationResult(
            backup_path: stdPath,
            ok: ok,
            quick_check_ok: quickCheckOK,
            quick_check_messages: quickCheckMsgs,
            foreign_key_violations: fkViolations,
            user_version: userVersion,
            schema_version: schemaVersion,
            table_count: tableNames.count,
            missing_tables: missingTables,
            manifest_present: manifestPresent,
            manifest_valid: manifestValid,
            errors: errors
        )
    }

    private static func sanitizeBackupPrefix(_ raw: String) -> String {
        let filtered = raw.trimmed.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return filtered.isEmpty ? "ielts-backup" : String(filtered.prefix(64))
    }

    private static func backupFilenameTimestamp(for date: Date) -> String {
        let interval = date.timeIntervalSince1970
        let wholeSec = floor(interval)
        let ms = max(0, min(999, Int(((interval - wholeSec) * 1000.0).rounded())))
        var sec = time_t(wholeSec)
        var t = tm()
        gmtime_r(&sec, &t)
        return String(
            format: "%04d%02d%02dT%02d%02d%02d%03dZ",
            Int(t.tm_year) + 1900, Int(t.tm_mon) + 1, Int(t.tm_mday),
            Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec), ms
        )
    }

    private static func runOnlineSQLiteBackup(from srcHandle: OpaquePointer, toPath destPath: String) throws {
        var destHandle: OpaquePointer?
        let openRC = sqlite3_open_v2(destPath, &destHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard openRC == SQLITE_OK, let dst = destHandle else {
            let msg = destHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(openRC)"
            if let destHandle { sqlite3_close_v2(destHandle) }
            throw DatabaseError.backupFailed(path: destPath, message: "Failed to open backup destination: \(msg)")
        }
        defer { sqlite3_close_v2(dst) }
        _ = sqlite3_exec(dst, "PRAGMA busy_timeout = 5000;", nil, nil, nil)

        guard let backup = sqlite3_backup_init(dst, "main", srcHandle, "main") else {
            let msg = String(cString: sqlite3_errmsg(dst))
            throw DatabaseError.backupFailed(path: destPath, message: "sqlite3_backup_init failed: \(msg)")
        }

        var stepRC: Int32 = SQLITE_OK
        var busyRetries = 0
        while true {
            stepRC = sqlite3_backup_step(backup, 128)
            if stepRC == SQLITE_DONE { break }
            if stepRC == SQLITE_OK { continue }
            if (stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED) && busyRetries < 500 {
                busyRetries += 1
                usleep(2_000)
                continue
            }
            break
        }
        let finishRC = sqlite3_backup_finish(backup)
        guard stepRC == SQLITE_DONE && finishRC == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(dst))
            throw DatabaseError.backupFailed(path: destPath, message: "sqlite3_backup failed (step=\(stepRC), finish=\(finishRC)): \(msg)")
        }

        // Convert snapshot cleanly to single-file rollback journal mode so no -wal/-shm sidecars are required.
        var errMsg: UnsafeMutablePointer<CChar>?
        let jmRC = sqlite3_exec(dst, "PRAGMA journal_mode = DELETE;", nil, nil, &errMsg)
        if let errMsg { sqlite3_free(errMsg) }
        if jmRC != SQLITE_OK {
            throw DatabaseError.backupFailed(path: destPath, message: "Failed finalizing backup journal_mode=DELETE (rc=\(jmRC)).")
        }
    }

    public static func isValidSHA256Hex(_ raw: String) -> Bool {
        let utf8 = raw.utf8
        guard utf8.count == 64 else { return false }
        for b in utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            if !isDigit && !isLowerHex { return false }
        }
        return true
    }

    private static func formatSHA256Hex(_ digest: SHA256.Digest) -> String {
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let hasMore: Bool = try autoreleasepool {
                guard let chunk = try fh.read(upToCount: 262_144), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
            if !hasMore { break }
        }
        return formatSHA256Hex(hasher.finalize())
    }

    private struct HashedFileSnapshot: Sendable {
        let digest: String
        let sizeBytes: Int64
        let mtimeISO: String?
        let cacheKey: AttachmentHashCacheKey?
    }

    private static func formatStatMtimeISO(_ st: Darwin.stat) -> String {
        let interval = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return ObsTimestamp.formatISO8601(Date(timeIntervalSince1970: interval))
    }

    private static func statMatches(_ a: Darwin.stat, _ b: Darwin.stat) -> Bool {
        a.st_dev == b.st_dev
            && a.st_ino == b.st_ino
            && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
            && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }

    private static func makeAttachmentHashCacheKey(resolvedPath: String, stat st: Darwin.stat) -> AttachmentHashCacheKey {
        AttachmentHashCacheKey(
            path: resolvedPath,
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec),
            sizeBytes: Int64(st.st_size)
        )
    }

    private static func makeAttachmentHashCacheKey(resolvedPath: String) -> (sizeBytes: Int64, mtimeISO: String, cacheKey: AttachmentHashCacheKey)? {
        var st = Darwin.stat()
        guard stat(resolvedPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (Int64(st.st_size), formatStatMtimeISO(st), makeAttachmentHashCacheKey(resolvedPath: resolvedPath, stat: st))
    }

    private static func sha256HexWithStat(ofFileAt url: URL, resolvedPath: String) throws -> HashedFileSnapshot {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }

        var preStat = Darwin.stat()
        let hasPreStat = (fstat(fh.fileDescriptor, &preStat) == 0 && (preStat.st_mode & S_IFMT) == S_IFREG)

        var hasher = SHA256()
        var bytesRead: Int64 = 0
        while true {
            let chunkCount: Int = try autoreleasepool {
                guard let chunk = try fh.read(upToCount: 262_144), !chunk.isEmpty else { return 0 }
                hasher.update(data: chunk)
                return chunk.count
            }
            if chunkCount == 0 { break }
            bytesRead += Int64(chunkCount)
        }
        let digest = formatSHA256Hex(hasher.finalize())

        var postStat = Darwin.stat()
        guard fstat(fh.fileDescriptor, &postStat) == 0, (postStat.st_mode & S_IFMT) == S_IFREG else {
            return HashedFileSnapshot(digest: digest, sizeBytes: bytesRead, mtimeISO: nil, cacheKey: nil)
        }

        let stSize = Int64(postStat.st_size)
        let sizeMatches = (bytesRead == stSize)
        let unchangedDuringRead = hasPreStat && statMatches(preStat, postStat)

        var pathStat = Darwin.stat()
        let pathMatchesFD = (stat(resolvedPath, &pathStat) == 0)
            && (pathStat.st_mode & S_IFMT) == S_IFREG
            && statMatches(pathStat, postStat)

        let cacheKey: AttachmentHashCacheKey? = (sizeMatches && unchangedDuringRead && pathMatchesFD)
            ? makeAttachmentHashCacheKey(resolvedPath: resolvedPath, stat: postStat)
            : nil

        return HashedFileSnapshot(
            digest: digest,
            sizeBytes: sizeMatches ? stSize : bytesRead,
            mtimeISO: formatStatMtimeISO(postStat),
            cacheKey: cacheKey
        )
    }

    private static func hashCandidate(
        _ item: AttachmentHashCandidate,
        hashFile: (@Sendable (URL) throws -> String)?
    ) -> AttachmentHashOutcome {
        do {
            let entrySize: Int64
            let entryMtime: String
            let digest: String
            let cacheKey: AttachmentHashCacheKey?

            if let customHash = hashFile {
                var preStat = Darwin.stat()
                let hasPreStat = (stat(item.resolvedPath, &preStat) == 0 && (preStat.st_mode & S_IFMT) == S_IFREG)
                digest = try customHash(item.fileURL)
                var postStat = Darwin.stat()
                let hasPostStat = (stat(item.resolvedPath, &postStat) == 0 && (postStat.st_mode & S_IFMT) == S_IFREG)
                if hasPostStat {
                    entrySize = Int64(postStat.st_size)
                    entryMtime = formatStatMtimeISO(postStat)
                    cacheKey = (hasPreStat && statMatches(preStat, postStat))
                        ? makeAttachmentHashCacheKey(resolvedPath: item.resolvedPath, stat: postStat)
                        : nil
                } else {
                    entrySize = item.size
                    entryMtime = item.mtime
                    cacheKey = nil
                }
            } else {
                let snapshot = try sha256HexWithStat(ofFileAt: item.fileURL, resolvedPath: item.resolvedPath)
                digest = snapshot.digest
                entrySize = snapshot.sizeBytes
                entryMtime = snapshot.mtimeISO ?? item.mtime
                cacheKey = snapshot.cacheKey
            }

            guard isValidSHA256Hex(digest) else {
                throw DatabaseError.backupFailed(path: item.resolvedPath, message: "Computed malformed SHA-256 digest.")
            }
            let entry = AttachmentManifestEntry(
                relative_path: item.relPath,
                size_bytes: entrySize,
                mtime_iso: entryMtime,
                sha256: digest
            )
            return .hashed(entry: entry, cacheKey: cacheKey)
        } catch {
            return .failed(relPath: item.relPath, errorDescription: error.localizedDescription)
        }
    }

    public static func buildAttachmentsManifest(
        createdAt: String,
        databasePath: String,
        backupPath: String,
        dbParentURL: URL,
        attachmentsRootURL: URL,
        maxWorkers: Int = min(ProcessInfo.processInfo.activeProcessorCount, attachmentHashMaxWorkers),
        hashFile: (@Sendable (URL) throws -> String)? = nil,
        onError: ((_ code: String, _ message: String) -> Void)? = nil
    ) -> AttachmentBackupManifest {
        let fm = FileManager.default
        var entries: [AttachmentManifestEntry] = []
        var totalBytes: Int64 = 0
        var skippedCount = 0
        var skippedFiles: [String] = []
        let resolvedBasePath = dbParentURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let basePrefix = resolvedBasePath.hasSuffix("/") ? resolvedBasePath : resolvedBasePath + "/"

        func recordSkipped(relPath: String, code: String, errorDescription: String) {
            skippedCount += 1
            let sanitizedRel = ObsSanitizer.sanitizeText(relPath, maxLength: 160)
            if skippedFiles.count < 20 { skippedFiles.append(sanitizedRel) }
            let detail = ObsSanitizer.sanitizeText(errorDescription, maxLength: 200)
            let msg = ObsSanitizer.sanitizeText(
                "Attachment manifest skipped '\(sanitizedRel)' (\(code)): \(detail)",
                maxLength: 256
            )
            ObsLog.database.error("\(msg, privacy: .public)")
            onError?(code, msg)
        }

        var isDir: ObjCBool = false
        var enumErrors: [(relPath: String, errorDescription: String)] = []
        var statErrors: [(relPath: String, errorDescription: String)] = []
        var candidates: [AttachmentHashCandidate] = []
        if fm.fileExists(atPath: attachmentsRootURL.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue,
           let enumerator = fm.enumerator(
               at: attachmentsRootURL,
               includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
               options: [.skipsHiddenFiles],
               errorHandler: { url, error in
                   let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                   let rel = resolved.hasPrefix(basePrefix) ? String(resolved.dropFirst(basePrefix.count)) : url.lastPathComponent
                   enumErrors.append((rel, error.localizedDescription))
                   return true
               }
           )
        {
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || name.hasSuffix(".tmp") { continue }
                let resolvedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
                let relPath = resolvedPath.hasPrefix(basePrefix)
                    ? String(resolvedPath.dropFirst(basePrefix.count))
                    : fileURL.lastPathComponent
                let rv: URLResourceValues
                do {
                    rv = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                } catch {
                    statErrors.append((relPath, error.localizedDescription))
                    continue
                }
                guard rv.isRegularFile == true else { continue }
                let size: Int64
                let mtime: String
                let cacheKey: AttachmentHashCacheKey?
                if let statInfo = makeAttachmentHashCacheKey(resolvedPath: resolvedPath) {
                    size = statInfo.sizeBytes
                    mtime = statInfo.mtimeISO
                    cacheKey = statInfo.cacheKey
                } else {
                    size = Int64(rv.fileSize ?? 0)
                    mtime = rv.contentModificationDate.map(ObsTimestamp.formatISO8601) ?? ""
                    cacheKey = nil
                }
                candidates.append(
                    AttachmentHashCandidate(
                        fileURL: fileURL,
                        resolvedPath: resolvedPath,
                        relPath: relPath,
                        size: size,
                        mtime: mtime,
                        cacheKey: cacheKey
                    )
                )
            }
        }

        for item in statErrors.sorted(by: { $0.relPath < $1.relPath }) {
            recordSkipped(relPath: item.relPath, code: "attachment_manifest_stat_failed", errorDescription: item.errorDescription)
        }

        var cacheMisses: [AttachmentHashCandidate] = []
        if !candidates.isEmpty {
            let immutableCandidates = candidates
            let lookupResult = attachmentHashCache.withLock { cache -> (hits: [AttachmentManifestEntry], hitBytes: Int64, misses: [AttachmentHashCandidate]) in
                var hits: [AttachmentManifestEntry] = []
                var hitBytes: Int64 = 0
                var misses: [AttachmentHashCandidate] = []
                hits.reserveCapacity(immutableCandidates.count)
                misses.reserveCapacity(immutableCandidates.count)
                for item in immutableCandidates {
                    if let key = item.cacheKey, let cached = cache.lookup(key), DatabaseManager.isValidSHA256Hex(cached) {
                        hits.append(
                            AttachmentManifestEntry(
                                relative_path: item.relPath,
                                size_bytes: item.size,
                                mtime_iso: item.mtime,
                                sha256: cached
                            )
                        )
                        hitBytes += item.size
                    } else {
                        misses.append(item)
                    }
                }
                return (hits, hitBytes, misses)
            }
            entries.reserveCapacity(candidates.count)
            entries.append(contentsOf: lookupResult.hits)
            totalBytes += lookupResult.hitBytes
            cacheMisses = lookupResult.misses
        }

        if !cacheMisses.isEmpty {
            cacheMisses.sort { $0.relPath < $1.relPath }
            let boundedWorkers = max(1, min(maxWorkers, attachmentHashMaxWorkers, cacheMisses.count))
            let outcomes: [AttachmentHashOutcome]
            if boundedWorkers == 1 {
                outcomes = cacheMisses.map { hashCandidate($0, hashFile: hashFile) }
            } else {
                let immutableMisses = cacheMisses
                let nextIndexLock = OSAllocatedUnfairLock<Int>(initialState: 0)
                let outcomesLock = OSAllocatedUnfairLock<[AttachmentHashOutcome?]>(
                    initialState: Array(repeating: nil, count: immutableMisses.count)
                )
                let group = DispatchGroup()
                for _ in 0..<boundedWorkers {
                    group.enter()
                    attachmentHashQueue.async {
                        attachmentHashWorkerSemaphore.wait()
                        defer {
                            attachmentHashWorkerSemaphore.signal()
                            group.leave()
                        }
                        while true {
                            let idx = nextIndexLock.withLock { current -> Int in
                                guard current < immutableMisses.count else { return -1 }
                                let claimed = current
                                current += 1
                                return claimed
                            }
                            if idx < 0 { break }
                            let outcome = DatabaseManager.hashCandidate(immutableMisses[idx], hashFile: hashFile)
                            outcomesLock.withLock { slots in
                                slots[idx] = outcome
                            }
                        }
                    }
                }
                group.wait()
                outcomes = outcomesLock.withLock { slots in
                    slots.enumerated().map { idx, slot in
                        slot ?? .failed(
                            relPath: immutableMisses[idx].relPath,
                            errorDescription: "Attachment hash worker did not produce an outcome."
                        )
                    }
                }
            }

            var newCacheEntries: [(AttachmentHashCacheKey, String)] = []
            newCacheEntries.reserveCapacity(outcomes.count)
            for outcome in outcomes {
                switch outcome {
                case .hashed(let entry, let cacheKey):
                    entries.append(entry)
                    totalBytes += entry.size_bytes
                    if let cacheKey {
                        newCacheEntries.append((cacheKey, entry.sha256))
                    }
                case .failed(let relPath, let errorDescription):
                    recordSkipped(relPath: relPath, code: "attachment_manifest_hash_failed", errorDescription: errorDescription)
                }
            }
            if !newCacheEntries.isEmpty {
                let entriesToCache = newCacheEntries
                attachmentHashCache.withLock { cache in
                    cache.insertBatch(entriesToCache, maxEntries: attachmentHashCacheMaxEntries)
                }
            }
        }

        for item in enumErrors.sorted(by: { $0.relPath < $1.relPath }) {
            recordSkipped(relPath: item.relPath, code: "attachment_manifest_enum_failed", errorDescription: item.errorDescription)
        }
        entries.sort { $0.relative_path < $1.relative_path }
        return AttachmentBackupManifest(
            created_at: createdAt,
            database_path: databasePath,
            backup_path: backupPath,
            attachments_root: attachmentsRootURL.path(percentEncoded: false),
            file_count: entries.count,
            total_bytes: totalBytes,
            entries: entries,
            skipped_file_count: skippedCount > 0 ? skippedCount : nil,
            skipped_files: skippedFiles.isEmpty ? nil : skippedFiles
        )
    }

    public static func pruneOldBackups(
        in dirURL: URL,
        prefix: String,
        keepCount: Int,
        onError: ((_ code: String, _ message: String) -> Void)? = nil
    ) -> [String] {
        guard keepCount > 0 else { return [] }
        let fm = FileManager.default
        let items: [URL]
        do {
            items = try fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.database.error("Failed listing backup directory during prune: \(detail, privacy: .public)")
            onError?("backup_prune_list_failed", "Failed listing backup directory during prune: \(detail)")
            return []
        }

        let matchingPrefix = prefix + "-"
        let snapshots: [(url: URL, modDate: Date)] = items.compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix(matchingPrefix), name.hasSuffix(".db"), !name.hasPrefix(".") else { return nil }
            let rv: URLResourceValues?
            do {
                rv = try url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.database.warning("Failed reading backup file metadata during prune: \(detail, privacy: .public)")
                onError?("backup_prune_stat_failed", "Failed reading backup file metadata during prune: \(detail)")
                rv = nil
            }
            guard rv?.isRegularFile != false else { return nil }
            return (url, rv?.contentModificationDate ?? .distantPast)
        }.sorted { a, b in
            if a.url.lastPathComponent != b.url.lastPathComponent {
                return a.url.lastPathComponent > b.url.lastPathComponent
            }
            return a.modDate > b.modDate
        }

        guard snapshots.count > keepCount else { return [] }
        var pruned: [String] = []
        for old in snapshots.dropFirst(keepCount) {
            do {
                try fm.removeItem(at: old.url)
                pruned.append(old.url.path(percentEncoded: false))
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.database.error("Failed removing old backup snapshot: \(detail, privacy: .public)")
                onError?("backup_prune_remove_failed", "Failed removing old backup snapshot: \(detail)")
                continue
            }
            let manifestPath = attachmentsManifestPath(forBackup: old.url.path(percentEncoded: false))
            if fm.fileExists(atPath: manifestPath) {
                do {
                    try fm.removeItem(atPath: manifestPath)
                } catch {
                    let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                    ObsLog.database.warning("Failed removing old backup manifest: \(detail, privacy: .public)")
                    onError?("backup_prune_manifest_remove_failed", "Failed removing old backup manifest: \(detail)")
                }
            }
        }
        return pruned
    }

    // MARK: - Read-Only AGY Data Integrity Linter (Blind Spot #1)

    private enum AgyLintJSONObjectDecodeResult<T> {
        case decoded(T)
        case validObjectDecodeFailed
        case invalidJSON
    }

    private struct AgyLintMaterialLogPartKey: Hashable {
        let logId: Int64
        let part: Int
    }

    public func runAgyLint() throws -> AgyLintReport {
        let checkedTables = [
            "practice_logs", "question_items", "writing_submissions",
            "speaking_sessions", "speaking_turns", "review_drills", "study_clips",
        ]

        return try performRead { conn in
            var issues: [AgyLintIssue] = []
            var rowsScanned: [String: Int] = Dictionary(uniqueKeysWithValues: checkedTables.map { ($0, 0) })

            func addError(_ table: String, _ rowId: Int64, _ field: String, _ code: String, _ message: String) {
                issues.append(AgyLintIssue(severity: "error", table: table, row_id: rowId, field: field, code: code, message: message))
            }
            func addWarning(_ table: String, _ rowId: Int64, _ field: String, _ code: String, _ message: String) {
                issues.append(AgyLintIssue(severity: "warning", table: table, row_id: rowId, field: field, code: code, message: message))
            }

            func checkJSON(_ raw: String, expectObject: Bool, expectArray: Bool, table: String, rowId: Int64, field: String) -> Any? {
                guard let data = raw.data(using: .utf8) else {
                    addError(table, rowId, field, "invalid_utf8_json", "\(field) is not valid UTF-8 JSON.")
                    return nil
                }
                guard let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                    addError(table, rowId, field, "invalid_json", "\(field) is not valid JSON.")
                    return nil
                }
                if expectObject && !(parsed is [String: Any]) {
                    addError(table, rowId, field, "expected_json_object", "\(field) must be a JSON object.")
                    return nil
                }
                if expectArray && !(parsed is [Any]) {
                    addError(table, rowId, field, "expected_json_array", "\(field) must be a JSON array.")
                    return nil
                }
                return parsed
            }

            func decodeJSONObject<T: Decodable>(
                _ type: T.Type,
                from raw: String,
                table: String,
                rowId: Int64,
                field: String
            ) -> AgyLintJSONObjectDecodeResult<T> {
                guard let data = raw.data(using: .utf8) else {
                    addError(table, rowId, field, "invalid_utf8_json", "\(field) is not valid UTF-8 JSON.")
                    return .invalidJSON
                }
                do {
                    return .decoded(try LenientJSON.decoder.decode(type, from: data))
                } catch {
                    if checkJSON(raw, expectObject: true, expectArray: false, table: table, rowId: rowId, field: field) != nil {
                        return .validObjectDecodeFailed
                    }
                    return .invalidJSON
                }
            }

            func checkDate(_ raw: String, table: String, rowId: Int64, field: String) {
                let t = raw.trimmed
                if t.count != 10 || DateFormatting.parseISODate(t) == nil {
                    addError(table, rowId, field, "invalid_iso_date", "\(field) '\(raw)' is not a valid YYYY-MM-DD date.")
                }
            }

            func checkBand(_ val: Double?, table: String, rowId: Int64, field: String) {
                guard let v = val else { return }
                if !v.isFinite || v < 0.0 || v > 9.0 {
                    addError(table, rowId, field, "band_out_of_range", "\(field) must be between 0.0 and 9.0 (got \(v)).")
                }
            }

            func checkCriterion(_ val: Double?, table: String, rowId: Int64, field: String) {
                guard let v = val else { return }
                if !v.isFinite || v < 0.0 || v > 9.0 {
                    addError(table, rowId, field, "band_out_of_range", "\(field) must be between 0 and 9 (got \(v)).")
                } else if v.rounded(.towardZero) != v {
                    addError(table, rowId, field, "criterion_not_integer", "\(field) must be an integer in 0...9 (got \(v)).")
                }
            }

            func checkDerivedBand(_ band: Double?, criteria: [Double?], table: String, rowId: Int64) {
                let present = criteria.compactMap { $0 }
                guard present.count == 4, present.allSatisfy(BandCalculator.isValidCriterionScore),
                      let expected = try? BandCalculator.skillBand(scores: present)
                else { return }
                if let band, abs(band - expected) <= 1e-9 { return }
                let actualStr = band.map { String($0) } ?? "NULL"
                addError(table, rowId, "band_overall", "band_overall_mismatch", "band_overall must equal derived \(expected) from criteria (got \(actualStr)).")
            }

            // Pre-check schema version before running v13+ column queries
            guard let userVersion = try conn.queryInt64("PRAGMA user_version;", cacheable: false) else {
                throw DatabaseError.invalidData("PRAGMA user_version returned no rows during agy-lint.")
            }
            if userVersion != Self.currentUserVersion {
                let isOutdated = userVersion < Self.currentUserVersion
                let code = isOutdated ? "schema_version_outdated" : "schema_version_unsupported"
                let message = isOutdated
                    ? "Database schema is outdated (user_version=\(userVersion) < \(Self.currentUserVersion)); run migration first (e.g. `python3 scripts/init_db.py --db <path>` or open in IELTSWorkbench)."
                    : "Database schema is newer than supported (user_version=\(userVersion) > \(Self.currentUserVersion)); update IELTSWorkbench before running agy-lint."
                addError("schema", 0, "user_version", code, message)
                return AgyLintReport(
                    database_path: databasePath,
                    ok: false,
                    error_count: 1,
                    warning_count: 0,
                    checked_tables: checkedTables,
                    rows_scanned: rowsScanned,
                    issues: issues
                )
            }

            // 0. Foreign key integrity check
            try conn.forEachRow("PRAGMA foreign_key_check;", cacheable: false) { r in
                addError(r.str(0), r.i64(1), r.str(2), "foreign_key_violation", "Foreign key violation referencing \(r.str(2)).")
            }

            // Lazy-load practice_materials block IDs per (log_id, part) only when an anchor references a block_id
            var materialBlockIdsByLogPart: [AgyLintMaterialLogPartKey: Set<String>?] = [:]
            func knownMaterialBlockIds(logId: Int64, part: Int) throws -> Set<String>? {
                let key = AgyLintMaterialLogPartKey(logId: logId, part: part)
                if let cached = materialBlockIdsByLogPart[key] {
                    return cached
                }
                let contentBlocksJSON = try conn.queryOne(
                    "SELECT content_blocks_json FROM practice_materials WHERE log_id = ? AND part = ?;",
                    logId, part,
                    cacheable: true
                ) { $0.str(0) }
                guard let contentBlocksJSON else {
                    materialBlockIdsByLogPart.updateValue(nil, forKey: key)
                    return nil
                }
                let blocks = PracticeMaterial.decodeContentBlocks(from: contentBlocksJSON)
                var ids = Set<String>()
                for b in blocks {
                    if let id = DataDomainUtil.nonEmpty(b.id) { ids.insert(id) }
                    if let lbl = DataDomainUtil.nonEmpty(b.label) { ids.insert(lbl) }
                }
                materialBlockIdsByLogPart[key] = ids
                return ids
            }

            // 1. practice_logs
            let validObjectiveSkills: Set<String> = ["listening", "reading"]
            let validAttemptStatuses: Set<String> = ["active", "archived"]
            try conn.forEachRow(
                "SELECT id, practiced_date, skill, test_name, raw_score, band_score, attempt_status FROM practice_logs ORDER BY id ASC;",
                cacheable: false
            ) { r in
                rowsScanned["practice_logs", default: 0] += 1
                let id = r.i64(0)
                checkDate(r.str(1), table: "practice_logs", rowId: id, field: "practiced_date")
                let skill = r.str(2)
                if !validObjectiveSkills.contains(skill) {
                    addError("practice_logs", id, "skill", "invalid_enum", "Invalid practice_logs.skill '\(skill)' (expected listening|reading).")
                }
                if r.str(3).trimmed.isEmpty {
                    addWarning("practice_logs", id, "test_name", "empty_required_field", "practice_logs.test_name is empty.")
                }
                if let raw = r.optInt(4), raw < 0 || raw > 40 {
                    addError("practice_logs", id, "raw_score", "score_out_of_range", "raw_score \(raw) is outside 0...40.")
                }
                checkBand(r.optDbl(5), table: "practice_logs", rowId: id, field: "band_score")
                let attStatus = r.str(6)
                if !validAttemptStatuses.contains(attStatus) {
                    addError("practice_logs", id, "attempt_status", "invalid_enum", "Invalid attempt_status '\(attStatus)'.")
                }
            }

            // 2. question_items
            try conn.forEachRow(
                """
                SELECT id, log_id, q_num, part, is_correct, is_guessed, options_json, evidence_anchor_json
                FROM question_items ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["question_items", default: 0] += 1
                let id = r.i64(0), logId = r.i64(1), qNum = r.i(2), part = r.i(3)
                if qNum < 1 {
                    addError("question_items", id, "q_num", "invalid_range", "q_num must be >= 1 (got \(qNum)).")
                }
                if !(1...4).contains(part) {
                    addError("question_items", id, "part", "invalid_range", "part must be in 1...4 (got \(part)).")
                }
                let isCorrect = r.i(4), isGuessed = r.i(5)
                if isCorrect != 0 && isCorrect != 1 {
                    addError("question_items", id, "is_correct", "invalid_bool", "is_correct must be 0 or 1 (got \(isCorrect)).")
                }
                if isGuessed != 0 && isGuessed != 1 {
                    addError("question_items", id, "is_guessed", "invalid_bool", "is_guessed must be 0 or 1 (got \(isGuessed)).")
                }
                let optionsRaw = r.str(6).trimmed
                if !optionsRaw.isEmpty && optionsRaw != "[]" {
                    _ = checkJSON(optionsRaw, expectObject: false, expectArray: true, table: "question_items", rowId: id, field: "options_json")
                }

                let anchorRaw = r.str(7).trimmed
                if !anchorRaw.isEmpty && anchorRaw != "{}" {
                    switch decodeJSONObject(EvidenceAnchor.self, from: anchorRaw, table: "question_items", rowId: id, field: "evidence_anchor_json") {
                    case .decoded(let anchor) where !anchor.isEmpty:
                        if let s = anchor.audioStartSec {
                            if !s.isFinite || s < 0 {
                                addError("question_items", id, "evidence_anchor_json", "invalid_anchor_bounds", "audio_start_sec must be >= 0 (got \(s)).")
                            }
                            if let e = anchor.audioEndSec, (!e.isFinite || e < s) {
                                addError("question_items", id, "evidence_anchor_json", "invalid_anchor_bounds", "audio_end_sec (\(e)) must be >= audio_start_sec (\(s)).")
                            }
                        } else if let e = anchor.audioEndSec, (!e.isFinite || e < 0) {
                            addError("question_items", id, "evidence_anchor_json", "invalid_anchor_bounds", "audio_end_sec must be >= 0 (got \(e)).")
                        }
                        if let blockId = DataDomainUtil.nonEmpty(anchor.blockId),
                           let knownBlocks = try knownMaterialBlockIds(logId: logId, part: part),
                           !knownBlocks.isEmpty,
                           !knownBlocks.contains(blockId)
                        {
                            addWarning("question_items", id, "evidence_anchor_json", "anchor_block_not_found", "evidence_anchor.block_id '\(blockId)' not found in practice_materials for log#\(logId) part \(part).")
                        }
                    case .decoded, .validObjectDecodeFailed:
                        addWarning("question_items", id, "evidence_anchor_json", "empty_anchor_payload", "evidence_anchor_json is non-empty JSON but decoded to an empty EvidenceAnchor.")
                    case .invalidJSON:
                        break
                    }
                }
            }

            // 3. writing_submissions
            let validTaskTypes: Set<String> = ["task1", "task2"]
            let validWritingStatuses: Set<String> = ["submitted", "graded"]
            try conn.forEachRow(
                """
                SELECT id, practiced_date, task_type, image_paths_json, essay_text, word_count,
                       duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score,
                       review_json, attempt_status
                FROM writing_submissions NOT INDEXED ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["writing_submissions", default: 0] += 1
                let id = r.i64(0)
                checkDate(r.str(1), table: "writing_submissions", rowId: id, field: "practiced_date")
                let tt = r.str(2)
                if !validTaskTypes.contains(tt) {
                    addError("writing_submissions", id, "task_type", "invalid_enum", "Invalid task_type '\(tt)'.")
                }
                let imgRaw = r.str(3).trimmed
                if !imgRaw.isEmpty && imgRaw != "[]" {
                    if let parsedArr = checkJSON(imgRaw, expectObject: false, expectArray: true, table: "writing_submissions", rowId: id, field: "image_paths_json") as? [Any] {
                        if parsedArr.contains(where: { !($0 is String) }) {
                            addError("writing_submissions", id, "image_paths_json", "invalid_element_type", "image_paths_json must contain only strings.")
                        }
                    }
                }
                let essayText = r.str(4)
                if r.i(5) < 0 {
                    addError("writing_submissions", id, "word_count", "invalid_range", "word_count must be >= 0.")
                }
                if r.i(6) < 0 {
                    addError("writing_submissions", id, "duration_sec", "invalid_range", "duration_sec must be >= 0.")
                }
                let status = r.str(7)
                if !validWritingStatuses.contains(status) {
                    addError("writing_submissions", id, "status", "invalid_enum", "Invalid writing status '\(status)'.")
                }
                let band = r.optDbl(8)
                let wCriteria = [r.optDbl(9), r.optDbl(10), r.optDbl(11), r.optDbl(12)]
                checkBand(band, table: "writing_submissions", rowId: id, field: "band_overall")
                checkCriterion(wCriteria[0], table: "writing_submissions", rowId: id, field: "tr_score")
                checkCriterion(wCriteria[1], table: "writing_submissions", rowId: id, field: "cc_score")
                checkCriterion(wCriteria[2], table: "writing_submissions", rowId: id, field: "lr_score")
                checkCriterion(wCriteria[3], table: "writing_submissions", rowId: id, field: "gra_score")
                checkDerivedBand(band, criteria: wCriteria, table: "writing_submissions", rowId: id)
                if status == "graded" && band == nil {
                    addWarning("writing_submissions", id, "band_overall", "graded_missing_band", "Graded writing submission has NULL band_overall.")
                }
                let reviewRaw = r.str(13).trimmed
                if !reviewRaw.isEmpty && reviewRaw != "{}" {
                    switch decodeJSONObject(WritingReviewPayload.self, from: reviewRaw, table: "writing_submissions", rowId: id, field: "review_json") {
                    case .decoded(let decoded) where decoded.schemaVersion > 0 && !decoded.isEmpty:
                        for alignErr in decoded.validateAlignment(against: essayText) {
                            addError("writing_submissions", id, "review_json", "alignment_error", alignErr)
                        }
                    case .decoded, .validObjectDecodeFailed:
                        addError("writing_submissions", id, "review_json", "invalid_schema", "review_json failed WritingReviewPayload decoding.")
                    case .invalidJSON:
                        break
                    }
                }
                let attStatus = r.str(14)
                if !validAttemptStatuses.contains(attStatus) {
                    addError("writing_submissions", id, "attempt_status", "invalid_enum", "Invalid attempt_status '\(attStatus)'.")
                }
            }

            // 4. speaking_sessions
            let validSpeakingStatuses: Set<String> = ["recorded", "graded"]
            try conn.forEachRow(
                """
                SELECT id, practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score,
                       review_json, attempt_status
                FROM speaking_sessions NOT INDEXED ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["speaking_sessions", default: 0] += 1
                let id = r.i64(0)
                checkDate(r.str(1), table: "speaking_sessions", rowId: id, field: "practiced_date")
                if r.str(2).trimmed.isEmpty {
                    addWarning("speaking_sessions", id, "topic_title", "empty_required_field", "speaking_sessions.topic_title is empty.")
                }
                let status = r.str(3)
                if !validSpeakingStatuses.contains(status) {
                    addError("speaking_sessions", id, "status", "invalid_enum", "Invalid speaking status '\(status)'.")
                }
                let band = r.optDbl(4)
                let sCriteria = [r.optDbl(5), r.optDbl(6), r.optDbl(7), r.optDbl(8)]
                checkBand(band, table: "speaking_sessions", rowId: id, field: "band_overall")
                checkCriterion(sCriteria[0], table: "speaking_sessions", rowId: id, field: "fc_score")
                checkCriterion(sCriteria[1], table: "speaking_sessions", rowId: id, field: "lr_score")
                checkCriterion(sCriteria[2], table: "speaking_sessions", rowId: id, field: "gra_score")
                checkCriterion(sCriteria[3], table: "speaking_sessions", rowId: id, field: "p_score")
                checkDerivedBand(band, criteria: sCriteria, table: "speaking_sessions", rowId: id)
                if status == "graded" && band == nil {
                    addWarning("speaking_sessions", id, "band_overall", "graded_missing_band", "Graded speaking session has NULL band_overall.")
                }
                let reviewRaw = r.str(9).trimmed
                if !reviewRaw.isEmpty && reviewRaw != "{}" {
                    switch decodeJSONObject(SpeakingSessionReviewPayload.self, from: reviewRaw, table: "speaking_sessions", rowId: id, field: "review_json") {
                    case .decoded(let decoded) where decoded.schemaVersion > 0 && !decoded.isEmpty:
                        for c in decoded.criteria {
                            checkCriterion(c.score, table: "speaking_sessions", rowId: id, field: "review_json.criteria.\(c.code)")
                        }
                    case .decoded, .validObjectDecodeFailed:
                        addError("speaking_sessions", id, "review_json", "invalid_schema", "review_json failed SpeakingSessionReviewPayload decoding.")
                    case .invalidJSON:
                        break
                    }
                }
                let attStatus = r.str(10)
                if !validAttemptStatuses.contains(attStatus) {
                    addError("speaking_sessions", id, "attempt_status", "invalid_enum", "Invalid attempt_status '\(attStatus)'.")
                }
            }

            // 5. speaking_turns
            try conn.forEachRow(
                """
                SELECT id, part, turn_order, question_audio_duration_sec, user_audio_duration_sec,
                       model_answer_audio_duration_sec, user_transcript, analysis_json, model_answer_text
                FROM speaking_turns ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["speaking_turns", default: 0] += 1
                let id = r.i64(0), part = r.i(1), turnOrder = r.i(2)
                if !(1...3).contains(part) {
                    addError("speaking_turns", id, "part", "invalid_range", "speaking_turns.part must be in 1...3 (got \(part)).")
                }
                if turnOrder < 0 {
                    addError("speaking_turns", id, "turn_order", "invalid_range", "turn_order must be >= 0 (got \(turnOrder)).")
                }
                for (colIdx, fieldName) in [(Int32(3), "question_audio_duration_sec"), (4, "user_audio_duration_sec"), (5, "model_answer_audio_duration_sec")] {
                    if let d = r.optDbl(colIdx), (!d.isFinite || d < 0) {
                        addError("speaking_turns", id, fieldName, "invalid_duration", "\(fieldName) must be >= 0 (got \(d)).")
                    }
                }
                let transcript = r.str(6), analysisRaw = r.str(7).trimmed, modelText = r.str(8)
                if !analysisRaw.isEmpty && analysisRaw != "{}" {
                    switch decodeJSONObject(SpeakingTurnAnalysisPayload.self, from: analysisRaw, table: "speaking_turns", rowId: id, field: "analysis_json") {
                    case .decoded(let decoded) where decoded.schemaVersion > 0 && !decoded.isEmpty:
                        for alignErr in decoded.validateAlignment(against: transcript, modelAnswerText: modelText) {
                            addError("speaking_turns", id, "analysis_json", "alignment_error", alignErr)
                        }
                        let hintsByLower = decoded.modelHighlightHintsMap()
                        for h in decoded.modelAnswerHighlights {
                            let meta = decoded.resolvedModelHighlightMeta(for: h, hintsByLower: hintsByLower)
                            if DataDomainUtil.isBlank(meta.hint) {
                                addWarning(
                                    "speaking_turns", id, "analysis_json", "missing_highlight_meaning",
                                    "Speaking model highlight \"\(h)\" has no meaning_hint in clippable_phrases."
                                )
                            }
                        }
                    case .decoded, .validObjectDecodeFailed:
                        addError("speaking_turns", id, "analysis_json", "invalid_schema", "analysis_json failed SpeakingTurnAnalysisPayload decoding.")
                    case .invalidJSON:
                        break
                    }
                }
            }

            // 6. review_drills
            let validDrillSkills: Set<String> = ["listening", "reading", "writing", "speaking"]
            let validDrillStatuses: Set<String> = ["pending", "submitted", "passed", "retry"]
            try conn.forEachRow(
                """
                SELECT id, skill, log_id, question_item_id, writing_submission_id, speaking_session_id,
                       speaking_turn_id, sort_order, payload_json, explanation, review_status,
                       user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback
                FROM review_drills ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["review_drills", default: 0] += 1
                let id = r.i64(0), skillRaw = r.str(1)
                let logId = r.optI64(2), qItemId = r.optI64(3), writingId = r.optI64(4), speakingId = r.optI64(5), turnId = r.optI64(6)
                let payloadRaw = r.str(8).trimmed, statusRaw = r.str(10)
                if !validDrillSkills.contains(skillRaw) {
                    addError("review_drills", id, "skill", "invalid_enum", "Invalid review_drills.skill '\(skillRaw)'.")
                }
                if !validDrillStatuses.contains(statusRaw) {
                    addError("review_drills", id, "review_status", "invalid_enum", "Invalid review_status '\(statusRaw)'.")
                }
                if let dur = r.optDbl(12), (!dur.isFinite || dur < 0) {
                    addError("review_drills", id, "user_audio_duration_sec", "invalid_duration", "user_audio_duration_sec must be >= 0.")
                }
                let validTarget: Bool = switch skillRaw {
                case "listening", "reading": logId != nil && writingId == nil && speakingId == nil && turnId == nil
                case "writing": writingId != nil && logId == nil && qItemId == nil && speakingId == nil && turnId == nil
                case "speaking": speakingId != nil && logId == nil && qItemId == nil && writingId == nil
                default: false
                }
                if !validTarget {
                    addError("review_drills", id, "target", "invalid_target_link", "Target foreign keys do not match skill '\(skillRaw)'.")
                }
                if payloadRaw.isEmpty || payloadRaw == "{}" {
                    if ReviewDrillSkill(rawValue: skillRaw) != nil && ReviewDrillStatus(rawValue: statusRaw) != nil {
                        addError("review_drills", id, "payload_json", "empty_payload", "review_drills.payload_json must not be empty.")
                    }
                } else if let parsedSkill = ReviewDrillSkill(rawValue: skillRaw),
                          ReviewDrillStatus(rawValue: statusRaw) != nil
                {
                    let drillCtx = ReviewDrillAlignmentContext(questionItemId: qItemId, speakingTurnId: turnId)
                    if parsedSkill == .speaking {
                        switch decodeJSONObject(SpokenRetellPayload.self, from: payloadRaw, table: "review_drills", rowId: id, field: "payload_json") {
                        case .decoded(let payload):
                            for alignErr in payload.validateAlignment(context: drillCtx) {
                                addError("review_drills", id, "payload_json", "alignment_error", alignErr)
                            }
                        case .validObjectDecodeFailed:
                            addError("review_drills", id, "payload_json", "alignment_error", "payload_json is not a valid SpokenRetellPayload JSON object")
                            if drillCtx.speakingTurnId == nil {
                                addError("review_drills", id, "payload_json", "alignment_error", "speaking_turn_id is required for spoken_retell drills")
                            }
                        case .invalidJSON:
                            break
                        }
                    } else {
                        switch decodeJSONObject(ClozeDrillPayload.self, from: payloadRaw, table: "review_drills", rowId: id, field: "payload_json") {
                        case .decoded(let payload):
                            for alignErr in payload.validateAlignment(skill: parsedSkill, context: drillCtx) {
                                addError("review_drills", id, "payload_json", "alignment_error", alignErr)
                            }
                        case .validObjectDecodeFailed:
                            addError("review_drills", id, "payload_json", "alignment_error", "payload_json is not a valid ClozeDrillPayload JSON object")
                        case .invalidJSON:
                            break
                        }
                    }
                } else {
                    _ = checkJSON(payloadRaw, expectObject: true, expectArray: false, table: "review_drills", rowId: id, field: "payload_json")
                }
            }

            // 7. study_clips
            let validClipSkills: Set<String> = ["listening", "reading", "writing", "speaking"]
            try conn.forEachRow(
                """
                SELECT id, selected_text, context_sentence, highlight_start, highlight_end, priority, skill,
                       is_mastered, recall_streak
                FROM study_clips ORDER BY id ASC;
                """,
                cacheable: false
            ) { r in
                rowsScanned["study_clips", default: 0] += 1
                let id = r.i64(0), sel = r.str(1), ctx = r.str(2)
                let hStart = r.i(3), hEnd = r.i(4), prio = r.i(5), skill = r.str(6), mastered = r.i(7), streak = r.i(8)
                if sel.trimmed.isEmpty {
                    addError("study_clips", id, "selected_text", "empty_required_field", "selected_text must not be empty.")
                }
                if ctx.trimmed.isEmpty {
                    addError("study_clips", id, "context_sentence", "empty_required_field", "context_sentence must not be empty.")
                }
                let maxBound = ctx.utf16.count
                if hStart < 0 || hEnd < hStart || hEnd > maxBound {
                    addError("study_clips", id, "highlight_bounds", "invalid_anchor_bounds", "highlight range [\(hStart), \(hEnd)) out of bounds for context_sentence (utf16 len=\(maxBound)).")
                }
                if !(0...3).contains(prio) {
                    addError("study_clips", id, "priority", "invalid_range", "priority must be in 0...3 (got \(prio)).")
                }
                if !validClipSkills.contains(skill) {
                    addError("study_clips", id, "skill", "invalid_enum", "Invalid study_clips.skill '\(skill)'.")
                }
                if mastered != 0 && mastered != 1 {
                    addError("study_clips", id, "is_mastered", "invalid_bool", "is_mastered must be 0 or 1 (got \(mastered)).")
                }
                if streak < 0 {
                    addError("study_clips", id, "recall_streak", "invalid_range", "recall_streak must be >= 0 (got \(streak)).")
                }
            }

            let errorCount = issues.filter { $0.severity == "error" }.count
            let warningCount = issues.filter { $0.severity == "warning" }.count
            return AgyLintReport(
                database_path: databasePath,
                ok: errorCount == 0,
                error_count: errorCount,
                warning_count: warningCount,
                checked_tables: checkedTables,
                rows_scanned: rowsScanned,
                issues: issues
            )
        }
    }
}
