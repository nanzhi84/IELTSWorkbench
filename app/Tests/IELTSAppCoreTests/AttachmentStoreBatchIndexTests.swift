import Foundation
import IELTSData
import XCTest

final class AttachmentStoreBatchIndexTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        AttachmentStore.purgeAllMemoryCaches()
        addTeardownBlock {
            AttachmentStore.purgeAllMemoryCaches()
        }
        tempDir = try makeTempDirectory(prefix: "ielts-attachment-batch-index-tests")
    }

    private func fileInode(at url: URL) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return try XCTUnwrap((attrs[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    func testRecordCachedMediaBatchCommitsAllEntriesInSingleWrite() throws {
        let dbURL = tempDir.appending(component: "batch_commit.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Empty batch must be a no-op and avoid creating media_url_index.json.
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        try store.recordCachedMediaBatch([], now: now)
        XCTAssertFalse(fm.fileExists(atPath: indexURL.path(percentEncoded: false)))

        // Save 30 audio files without writing media_url_index.json per file.
        var batchEntries: [(remoteURL: String, relativePath: String)] = []
        batchEntries.reserveCapacity(30)
        for idx in 0..<30 {
            let rel = try store.saveAttachment(
                data: Data("batch-audio-payload-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "wav"
            )
            batchEntries.append((
                remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/batch_\(idx).wav",
                relativePath: rel
            ))
        }
        XCTAssertFalse(fm.fileExists(atPath: indexURL.path(percentEncoded: false)), "saveAttachment must not write media_url_index.json")

        // Single batch commit writes all 30 entries at once.
        try store.recordCachedMediaBatch(batchEntries, now: now)
        XCTAssertTrue(fm.fileExists(atPath: indexURL.path(percentEncoded: false)))
        let inodeAfterFirstCommit = try fileInode(at: indexURL)

        let rawData = try Data(contentsOf: indexURL)
        let decoded = try JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        XCTAssertEqual(decoded?.count, 30)

        for entry in batchEntries {
            XCTAssertEqual(
                store.cachedRelativePath(forRemoteURL: entry.remoteURL, now: now, touchThreshold: 3600),
                entry.relativePath
            )
        }

        // Re-recording identical entries within the 3600s freshness window must skip rewriting the index.
        try store.recordCachedMediaBatch(batchEntries, now: now.addingTimeInterval(120))
        XCTAssertEqual(try fileInode(at: indexURL), inodeAfterFirstCommit)

        // Updating past the 3600s threshold rewrites the index atomically with no leftover temp files.
        try store.recordCachedMediaBatch(batchEntries, now: now.addingTimeInterval(4000))
        let leftoverTemps = try fm.contentsOfDirectory(at: store.attachmentsDirectoryURL, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".tmp") }
        XCTAssertTrue(leftoverTemps.isEmpty, "Batch index commit must not leave .tmp files behind")
    }

    func testRecordCachedMediaBatchValidatesAllEntriesAtomicallyBeforeMutatingIndex() throws {
        let dbURL = tempDir.appending(component: "batch_atomic.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let seedRel = try store.saveAndRecordCachedMedia(
            data: Data("seed-audio".utf8),
            kind: .audio,
            preferredExtension: "wav",
            remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/seed.wav"
        )
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        let originalInode = try fileInode(at: indexURL)
        let originalBytes = try Data(contentsOf: indexURL)

        let validRel = try store.saveAttachment(data: Data("valid-audio".utf8), kind: .audio, preferredExtension: "wav")
        XCTAssertThrowsError(
            try store.recordCachedMediaBatch([
                (remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/valid_new.wav", relativePath: validRel),
                (remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/bad_path.wav", relativePath: "../outside/escape.wav"),
            ], now: now)
        )

        XCTAssertEqual(try fileInode(at: indexURL), originalInode)
        XCTAssertEqual(try Data(contentsOf: indexURL), originalBytes)
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/seed.wav"), seedRel)
        XCTAssertNil(store.cachedRelativePath(forRemoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/valid_new.wav"))
    }

    func testRecordCachedMediaBatchPreservesCorruptIndexBackupSemantics() throws {
        let dbURL = tempDir.appending(component: "batch_corrupt.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        try fm.createDirectory(at: store.attachmentsDirectoryURL, withIntermediateDirectories: true)
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        let corruptPayload = Data("{corrupted-batch-index".utf8)
        try corruptPayload.write(to: indexURL)
        AttachmentStore.purgeAllMemoryCaches()

        let rel1 = try store.saveAttachment(data: Data("recover-1".utf8), kind: .audio, preferredExtension: "wav")
        let rel2 = try store.saveAttachment(data: Data("recover-2".utf8), kind: .audio, preferredExtension: "wav")
        try store.recordCachedMediaBatch([
            (remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/recover_1.wav", relativePath: rel1),
            (remoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/recover_2.wav", relativePath: rel2),
        ], now: now)

        let backups = try fm.contentsOfDirectory(at: store.attachmentsDirectoryURL, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("media_url_index.json.corrupt.") }
        XCTAssertEqual(backups.count, 1, "Expected corrupt media_url_index.json to be backed up before batch write")
        XCTAssertEqual(try Data(contentsOf: backups[0]), corruptPayload)
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/recover_1.wav", now: now), rel1)
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: "https://chuguo-cos.koocdn.com/ielts/speaking/recover_2.wav", now: now), rel2)
    }

    func testRecordCachedMediaBatchOutperformsSerialWritesOnPopulatedIndex() throws {
        let serialDB = tempDir.appending(component: "serial_bench.db", directoryHint: .notDirectory)
        let batchDB = tempDir.appending(component: "batch_bench.db", directoryHint: .notDirectory)
        let serialStore = AttachmentStore(databasePath: serialDB.path(percentEncoded: false))
        let batchStore = AttachmentStore(databasePath: batchDB.path(percentEncoded: false))
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Seed both stores with a populated 400-entry media index.
        let seedRelSerial = try serialStore.saveAttachment(data: Data("seed".utf8), kind: .audio, preferredExtension: "wav")
        let seedRelBatch = try batchStore.saveAttachment(data: Data("seed".utf8), kind: .audio, preferredExtension: "wav")
        let seedSerialEntries = (0..<400).map { (remoteURL: "https://chuguo-cos.koocdn.com/ielts/seed_\($0).wav", relativePath: seedRelSerial) }
        let seedBatchEntries = (0..<400).map { (remoteURL: "https://chuguo-cos.koocdn.com/ielts/seed_\($0).wav", relativePath: seedRelBatch) }
        try serialStore.recordCachedMediaBatch(seedSerialEntries, now: now)
        try batchStore.recordCachedMediaBatch(seedBatchEntries, now: now)

        let newEntriesSerial = try (0..<30).map { idx -> (remoteURL: String, relativePath: String) in
            let rel = try serialStore.saveAttachment(data: Data("new-serial-\(idx)".utf8), kind: .audio, preferredExtension: "wav")
            return (remoteURL: "https://chuguo-cos.koocdn.com/ielts/new_\(idx).wav", relativePath: rel)
        }
        let newEntriesBatch = try (0..<30).map { idx -> (remoteURL: String, relativePath: String) in
            let rel = try batchStore.saveAttachment(data: Data("new-batch-\(idx)".utf8), kind: .audio, preferredExtension: "wav")
            return (remoteURL: "https://chuguo-cos.koocdn.com/ielts/new_\(idx).wav", relativePath: rel)
        }

        let serialStart = ContinuousClock.now
        for entry in newEntriesSerial {
            try serialStore.recordCachedMedia(remoteURL: entry.remoteURL, relativePath: entry.relativePath, now: now)
        }
        let serialElapsed = serialStart.duration(to: .now)

        let batchStart = ContinuousClock.now
        try batchStore.recordCachedMediaBatch(newEntriesBatch, now: now)
        let batchElapsed = batchStart.duration(to: .now)

        XCTAssertLessThan(
            batchElapsed,
            serialElapsed,
            "Expected single batch commit (\(batchElapsed)) to be faster than 30 serial commits (\(serialElapsed))"
        )
    }
}
