import CryptoKit
import Foundation
import os
import SQLite3
import XCTest
import IELTSData

final class BackupParallelHashingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-backup-parallel-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        DatabaseManager.clearAttachmentHashCacheForTesting()
    }

    override func tearDownWithError() throws {
        DatabaseManager.clearAttachmentHashCacheForTesting()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func executeRawSQL(at dbPath: String, sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath): \(msg)")
            return
        }
        defer { sqlite3_close_v2(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if execRC != SQLITE_OK {
            let desc = errMsg.map { String(cString: $0) } ?? "rc=\(execRC)"
            sqlite3_free(errMsg)
            XCTFail("SQLite exec failed (\(sql)): \(desc)")
        }
    }

    private func expectedSHA256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testCreateBackupSnapshotReleasesReadPoolBeforeManifestHashing() throws {
        let dbURL = tempDir.appendingPathComponent("read_pool_release.db")
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        for idx in 0..<4 {
            let payload = Data(repeating: UInt8(idx + 1), count: 16_384)
            _ = try db.attachmentStore.saveAttachment(data: payload, kind: .audio, preferredExtension: "mp3")
        }

        let manifestStarted = DispatchSemaphore(value: 0)
        let allowManifestToProceed = DispatchSemaphore(value: 0)
        let backupResultBox = OSAllocatedUnfairLock<Result<DatabaseBackupSnapshotResult, Error>?>(initialState: nil)
        let backupGroup = DispatchGroup()

        backupGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { backupGroup.leave() }
            let result = Result {
                try db.createBackupSnapshot(prefix: "pool-release", keepCount: 5) {
                    manifestStarted.signal()
                    _ = allowManifestToProceed.wait(timeout: .now() + 10)
                }
            }
            backupResultBox.withLock { $0 = result }
        }

        defer { allowManifestToProceed.signal() }
        XCTAssertEqual(
            manifestStarted.wait(timeout: .now() + 10),
            .success,
            "Timed out waiting for backup to reach post-SQLite manifest phase"
        )

        // Verify ALL read-pool slots are available while backup is in manifest phase.
        // If createBackupSnapshot were still holding a performRead slot, acquiring all slots would fail.
        XCTAssertTrue(
            db.acquireAllReadPoolSlotsForTesting(timeoutSeconds: 2.0),
            "All read-pool slots must be available while createBackupSnapshot hashes attachments"
        )

        // Also execute concurrent SQLite read queries while manifest hashing is paused.
        let readerErrors = OSAllocatedUnfairLock<[String]>(initialState: [])
        let readerGroup = DispatchGroup()
        for readerIdx in 0..<4 {
            readerGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { readerGroup.leave() }
                do {
                    let lint = try db.runAgyLint()
                    if !lint.ok {
                        readerErrors.withLock { $0.append("Reader \(readerIdx) lint not ok: \(lint.issues)") }
                    }
                } catch {
                    readerErrors.withLock { $0.append("Reader \(readerIdx) failed: \(error.localizedDescription)") }
                }
            }
        }
        readerGroup.wait()

        XCTAssertTrue(
            readerErrors.withLock { $0.isEmpty },
            "Concurrent reads during manifest phase failed: \(readerErrors.withLock { $0 })"
        )

        allowManifestToProceed.signal()
        backupGroup.wait()

        let snapshot = try XCTUnwrap(backupResultBox.withLock { $0 }).get()
        XCTAssertEqual(snapshot.attachment_count, 4)
        let verification = try DatabaseManager.verifyBackupSnapshot(at: snapshot.backup_path)
        XCTAssertTrue(verification.ok, "Backup verification failed: \(verification.errors)")
        XCTAssertTrue(verification.manifest_present)
        XCTAssertTrue(verification.manifest_valid)
    }

    func testBuildAttachmentsManifestHashesConcurrentlyAndMatchesSingleThreadedDigests() throws {
        let dbURL = tempDir.appendingPathComponent("parallel_hash.db")
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        var expectedByRelPath: [String: (size: Int64, sha256: String)] = [:]
        var expectedTotalBytes: Int64 = 0

        for idx in 0..<12 {
            let size = 32_768 + idx * 4_096
            var bytes = [UInt8](repeating: 0, count: size)
            for i in 0..<size {
                bytes[i] = UInt8((i &* 31 &+ idx &* 17) & 0xFF)
            }
            let data = Data(bytes)
            let kind: AttachmentKind = (idx % 2 == 0) ? .audio : .image
            let ext = (idx % 2 == 0) ? "mp3" : "png"
            let relPath = try db.attachmentStore.saveAttachment(data: data, kind: kind, preferredExtension: ext)
            expectedByRelPath[relPath] = (Int64(data.count), expectedSHA256Hex(data))
            expectedTotalBytes += Int64(data.count)
        }

        DatabaseManager.clearAttachmentHashCacheForTesting()
        let concurrencyState = OSAllocatedUnfairLock<(active: Int, maxObserved: Int)>(initialState: (0, 0))
        let multiCoreBarrier = DispatchSemaphore(value: 0)
        let targetParallel = min(ProcessInfo.processInfo.activeProcessorCount, DatabaseManager.attachmentHashMaxWorkers)
        let dbParentURL = dbURL.standardizedFileURL.deletingLastPathComponent()

        let manifest = DatabaseManager.buildAttachmentsManifest(
            createdAt: "2026-12-25T00:00:00Z",
            databasePath: dbURL.path,
            backupPath: tempDir.appendingPathComponent("backups/test.db").path,
            dbParentURL: dbParentURL,
            attachmentsRootURL: db.attachmentStore.attachmentsDirectoryURL,
            maxWorkers: targetParallel,
            hashFile: { url in
                let activeNow = concurrencyState.withLock { state -> Int in
                    state.active += 1
                    if state.active > state.maxObserved {
                        state.maxObserved = state.active
                    }
                    return state.active
                }
                if targetParallel >= 2 {
                    if activeNow >= 2 {
                        multiCoreBarrier.signal()
                    } else {
                        _ = multiCoreBarrier.wait(timeout: .now() + 2)
                        multiCoreBarrier.signal()
                    }
                }
                defer {
                    concurrencyState.withLock { state in
                        state.active -= 1
                    }
                }
                return try DatabaseManager.sha256Hex(ofFileAt: url)
            }
        )

        let maxObserved = concurrencyState.withLock { $0.maxObserved }
        if targetParallel >= 2 {
            XCTAssertGreaterThanOrEqual(maxObserved, 2, "Expected concurrent hashing across multiple workers")
        }
        XCTAssertLessThanOrEqual(
            maxObserved,
            DatabaseManager.attachmentHashMaxWorkers,
            "Parallel hashing must stay bounded by attachmentHashMaxWorkers"
        )

        XCTAssertEqual(manifest.file_count, expectedByRelPath.count)
        XCTAssertEqual(manifest.total_bytes, expectedTotalBytes)
        XCTAssertNil(manifest.skipped_file_count)
        XCTAssertNil(manifest.skipped_files)

        let relPaths = manifest.entries.map(\.relative_path)
        XCTAssertEqual(relPaths, relPaths.sorted(), "Manifest entries must be sorted by relative_path")
        for entry in manifest.entries {
            let expected = try XCTUnwrap(expectedByRelPath[entry.relative_path], "Unexpected entry \(entry.relative_path)")
            XCTAssertEqual(entry.size_bytes, expected.size)
            XCTAssertEqual(entry.sha256, expected.sha256)
        }
    }

    func testBuildAttachmentsManifestCollectsErrorsDeterministicallyUnderParallelHashing() throws {
        let dbURL = tempDir.appendingPathComponent("parallel_errors.db")
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        let attachmentsRoot = db.attachmentStore.attachmentsDirectoryURL
        try FileManager.default.createDirectory(at: attachmentsRoot, withIntermediateDirectories: true)

        let names = ["z_fail.bin", "a_ok.bin", "m_fail.bin", "b_fail.bin", "c_ok.bin"]
        for name in names {
            let fileURL = attachmentsRoot.appendingPathComponent(name, isDirectory: false)
            try Data("payload-\(name)".utf8).write(to: fileURL)
        }

        DatabaseManager.clearAttachmentHashCacheForTesting()
        var recordedCallbacks: [(code: String, message: String)] = []
        let dbParentURL = dbURL.standardizedFileURL.deletingLastPathComponent()

        let manifest = DatabaseManager.buildAttachmentsManifest(
            createdAt: "2026-12-25T00:00:00Z",
            databasePath: dbURL.path,
            backupPath: tempDir.appendingPathComponent("backups/err.db").path,
            dbParentURL: dbParentURL,
            attachmentsRootURL: attachmentsRoot,
            maxWorkers: 4,
            hashFile: { url in
                if url.lastPathComponent.contains("_fail") {
                    if url.lastPathComponent.hasPrefix("b_") {
                        Thread.sleep(forTimeInterval: 0.015)
                    } else if url.lastPathComponent.hasPrefix("m_") {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    throw NSError(domain: "BackupTest", code: 13, userInfo: [NSLocalizedDescriptionKey: "Simulated read failure"])
                }
                return try DatabaseManager.sha256Hex(ofFileAt: url)
            },
            onError: { code, message in
                recordedCallbacks.append((code, message))
            }
        )

        XCTAssertEqual(manifest.file_count, 2)
        XCTAssertEqual(manifest.entries.map(\.relative_path), ["attachments/a_ok.bin", "attachments/c_ok.bin"])
        XCTAssertEqual(manifest.skipped_file_count, 3)
        XCTAssertEqual(
            manifest.skipped_files,
            ["attachments/b_fail.bin", "attachments/m_fail.bin", "attachments/z_fail.bin"],
            "skipped_files must be deterministically ordered by relative_path"
        )
        XCTAssertEqual(recordedCallbacks.count, 3)
        XCTAssertTrue(recordedCallbacks.allSatisfy { $0.code == "attachment_manifest_hash_failed" })
        XCTAssertTrue(recordedCallbacks[0].message.contains("attachments/b_fail.bin"))
        XCTAssertTrue(recordedCallbacks[1].message.contains("attachments/m_fail.bin"))
        XCTAssertTrue(recordedCallbacks[2].message.contains("attachments/z_fail.bin"))
    }

    func testAttachmentHashCacheUsesBoundedPartialEviction() {
        var cache = DatabaseManager.AttachmentHashCacheState()
        let maxEntries = 8
        let keys: [DatabaseManager.AttachmentHashCacheKey] = (0..<9).map { idx in
            DatabaseManager.AttachmentHashCacheKey(
                path: "/tmp/att_\(idx).mp3",
                mtimeSec: 1_700_000_000 + idx,
                mtimeNsec: 0,
                sizeBytes: Int64(1024 + idx)
            )
        }
        let digestFor: (Int) -> String = { idx in
            String(repeating: String(format: "%x", idx), count: 64)
        }

        // Fill cache to capacity (8 entries).
        cache.insertBatch((0..<8).map { (keys[$0], digestFor($0)) }, maxEntries: maxEntries)
        XCTAssertEqual(cache.entries.count, 8)

        // Touch keys[0] and keys[1] so they become recently used.
        XCTAssertEqual(cache.lookup(keys[0]), digestFor(0))
        XCTAssertEqual(cache.lookup(keys[1]), digestFor(1))

        // Insert 9th entry to trigger bounded partial eviction (target = (8 * 3) / 4 = 6).
        cache.insertBatch([(keys[8], digestFor(8))], maxEntries: maxEntries)
        XCTAssertEqual(cache.entries.count, 6, "Cache should retain 75% of maxEntries instead of full wipe")

        // Recently used keys[0], keys[1] and newly inserted keys[8] must remain warm.
        XCTAssertEqual(cache.lookup(keys[0]), digestFor(0))
        XCTAssertEqual(cache.lookup(keys[1]), digestFor(1))
        XCTAssertEqual(cache.lookup(keys[8]), digestFor(8))

        // Oldest untouched entries (keys[2], keys[3], keys[4]) should have been evicted.
        XCTAssertNil(cache.lookup(keys[2]))
        XCTAssertNil(cache.lookup(keys[3]))
        XCTAssertNil(cache.lookup(keys[4]))
    }

    func testPreMigrationBackupCompletesBeforeMigrationAndVerifiesCleanly() throws {
        let dbURL = tempDir.appendingPathComponent("pre_migration_parallel.db")
        var expectedDigests: [String: String] = [:]

        do {
            let db = try DatabaseManager(path: dbURL.path)
            defer { db.close() }
            for idx in 0..<6 {
                let data = Data("pre-migration-payload-\(idx)-\(String(repeating: "x", count: 4096))".utf8)
                let rel = try db.attachmentStore.saveAttachment(data: data, kind: .audio, preferredExtension: "mp3")
                expectedDigests[rel] = expectedSHA256Hex(data)
            }
        }

        DatabaseManager.clearAttachmentHashCacheForTesting()
        try executeRawSQL(at: dbURL.path, sql: "PRAGMA user_version = 1200;")
        let migrated = try DatabaseManager(path: dbURL.path)
        defer { migrated.close() }

        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1400)

        let backupsDir = tempDir.appendingPathComponent("backups", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
        let preV14 = files.filter { $0.lastPathComponent.hasPrefix("pre-v1400-") && $0.pathExtension == "db" }
        XCTAssertEqual(preV14.count, 1)

        let backupPath = preV14[0].path
        let manifestPath = DatabaseManager.attachmentsManifestPath(forBackup: backupPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestPath))

        let manifest = try JSONDecoder().decode(
            AttachmentBackupManifest.self,
            from: Data(contentsOf: URL(fileURLWithPath: manifestPath))
        )
        XCTAssertEqual(manifest.file_count, expectedDigests.count)
        for entry in manifest.entries {
            XCTAssertEqual(entry.sha256, expectedDigests[entry.relative_path])
        }

        let verify = try DatabaseManager.verifyBackupSnapshot(at: backupPath)
        XCTAssertTrue(verify.ok, "Pre-migration backup verification failed: \(verify.errors)")
        XCTAssertEqual(verify.user_version, 1200)
        XCTAssertTrue(verify.manifest_present)
        XCTAssertTrue(verify.manifest_valid)
    }

    func testBuildAttachmentsManifestFstatBindingAndConcurrentReplaceAvoidsStaleCachePoisoning() throws {
        let dbURL = tempDir.appendingPathComponent("fstat_toctou.db")
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        let attachmentsRoot = db.attachmentStore.attachmentsDirectoryURL
        try FileManager.default.createDirectory(at: attachmentsRoot, withIntermediateDirectories: true)
        let targetURL = attachmentsRoot.appendingPathComponent("media_url_index.json", isDirectory: false)
        let dbParentURL = dbURL.standardizedFileURL.deletingLastPathComponent()

        let v1 = Data("{\"version\":1,\"entries\":[\"a\"]}".utf8)
        let v2 = Data("{\"version\":2,\"entries\":[\"a\",\"b\",\"longer-payload-for-size-delta\"]}".utf8)
        let v3 = Data("{\"version\":3,\"entries\":[\"final-v3-payload\"]}".utf8)
        try v1.write(to: targetURL, options: [.atomic])

        // 1. Default FD-bound fstat path (hashFile == nil) hashes v1 and caches it cleanly.
        DatabaseManager.clearAttachmentHashCacheForTesting()
        let first = DatabaseManager.buildAttachmentsManifest(
            createdAt: "2026-12-25T00:00:00Z",
            databasePath: dbURL.path,
            backupPath: tempDir.appendingPathComponent("backups/f1.db").path,
            dbParentURL: dbParentURL,
            attachmentsRootURL: attachmentsRoot
        )
        XCTAssertEqual(first.file_count, 1)
        XCTAssertEqual(first.entries[0].size_bytes, Int64(v1.count))
        XCTAssertEqual(first.entries[0].sha256, expectedSHA256Hex(v1))
        XCTAssertEqual(DatabaseManager.attachmentHashCacheCountForTesting(), 1)

        // 2. Concurrent atomic replacement between Phase 1 stat and Phase 3 hash must record v2's
        //    consistent (size_bytes, sha256) and must NOT poison the static cache with stale metadata.
        DatabaseManager.clearAttachmentHashCacheForTesting()
        let replaced = DatabaseManager.buildAttachmentsManifest(
            createdAt: "2026-12-25T00:00:01Z",
            databasePath: dbURL.path,
            backupPath: tempDir.appendingPathComponent("backups/f2.db").path,
            dbParentURL: dbParentURL,
            attachmentsRootURL: attachmentsRoot,
            maxWorkers: 2,
            hashFile: { url in
                try v2.write(to: url, options: [.atomic])
                return try DatabaseManager.sha256Hex(ofFileAt: url)
            }
        )
        XCTAssertEqual(replaced.file_count, 1)
        XCTAssertEqual(replaced.entries[0].size_bytes, Int64(v2.count))
        XCTAssertEqual(replaced.entries[0].sha256, expectedSHA256Hex(v2))
        XCTAssertEqual(
            DatabaseManager.attachmentHashCacheCountForTesting(),
            0,
            "Mid-hash file replacement must skip inserting into process-global cache"
        )

        // 3. Subsequent default fstat run picks up v3 after atomic replacement cleanly.
        try v3.write(to: targetURL, options: [.atomic])
        let third = DatabaseManager.buildAttachmentsManifest(
            createdAt: "2026-12-25T00:00:02Z",
            databasePath: dbURL.path,
            backupPath: tempDir.appendingPathComponent("backups/f3.db").path,
            dbParentURL: dbParentURL,
            attachmentsRootURL: attachmentsRoot
        )
        XCTAssertEqual(third.file_count, 1)
        XCTAssertEqual(third.entries[0].size_bytes, Int64(v3.count))
        XCTAssertEqual(third.entries[0].sha256, expectedSHA256Hex(v3))
        XCTAssertEqual(DatabaseManager.attachmentHashCacheCountForTesting(), 1)
    }
}
