#if canImport(AppKit)
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
import IELTSData
import IELTSViews

final class AttachmentStoreImageCacheTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        AttachmentStore.purgeAllMemoryCaches()
        addTeardownBlock {
            AttachmentStore.purgeAllMemoryCaches()
        }
        tempDir = try makeTempDirectory(prefix: "ielts-attachment-image-cache-tests")
    }

    private func makePNGData(seed: UInt8) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels: [UInt8] = [
            seed,
            seed &+ 53,
            seed &+ 107,
            255,
            seed &+ 17,
            seed &+ 71,
            seed &+ 131,
            255,
            seed &+ 29,
            seed &+ 89,
            seed &+ 149,
            255,
            seed &+ 43,
            seed &+ 97,
            seed &+ 163,
            255,
        ]
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: &pixels,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "AttachmentStoreImageCacheTests", code: 1)
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "AttachmentStoreImageCacheTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "AttachmentStoreImageCacheTests", code: 3)
        }
        return mutableData as Data
    }

    func testWarmCacheHitsAndPostWriteAndOrphanPruneInvalidation() throws {
        let dbURL = tempDir.appending(component: "image_cache_invalidation.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let pngData = try makePNGData(seed: 42)
        let relPath = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        let aliasRelPath = "data/\(relPath)"
        let absURL = try XCTUnwrap(store.resolveAbsoluteURL(forRelativePath: relPath))

        // Cold cache before first load
        XCTAssertNil(AttachmentStore.cachedImage(atPath: absURL.path(percentEncoded: false), maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        // Populate cache via both canonical and alias relative paths
        XCTAssertNotNil(store.loadImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNotNil(store.loadImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        // Warm cache hits succeed for absolute, canonical relative, and alias relative paths
        XCTAssertNotNil(AttachmentStore.cachedImage(atPath: absURL.path(percentEncoded: false), maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNotNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNotNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        let warmedMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(warmedMetrics.relativeVersionCount, 2)
        XCTAssertEqual(warmedMetrics.reverseIndexBucketCount, 1)
        XCTAssertEqual(warmedMetrics.reverseIndexTotalKeyCount, 2)

        // Post-write invalidation (reuse existing payload path) clears path, relative, and alias keys
        let epochBeforeWrite = AttachmentStore.currentMutationEpoch
        _ = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        XCTAssertNotEqual(AttachmentStore.currentMutationEpoch, epochBeforeWrite)
        XCTAssertNil(AttachmentStore.cachedImage(atPath: absURL.path(percentEncoded: false), maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        let postWriteMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postWriteMetrics.relativeVersionCount, 0)
        XCTAssertEqual(postWriteMetrics.reverseIndexBucketCount, 0)
        XCTAssertEqual(postWriteMetrics.reverseIndexTotalKeyCount, 0)

        // Re-warm cache, then delete via orphan prune and verify invalidation
        XCTAssertNotNil(store.loadImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNotNil(store.loadImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNotNil(AttachmentStore.cachedImage(atPath: absURL.path(percentEncoded: false), maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-7200)],
            ofItemAtPath: absURL.path(percentEncoded: false)
        )
        let epochBeforePrune = AttachmentStore.currentMutationEpoch
        let pruned = store.pruneOrphanAttachments(referencedPaths: [], minimumAgeSeconds: 60, now: now)
        XCTAssertEqual(pruned, 1)
        XCTAssertNotEqual(AttachmentStore.currentMutationEpoch, epochBeforePrune)
        XCTAssertNil(AttachmentStore.cachedImage(atPath: absURL.path(percentEncoded: false), maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))
        XCTAssertNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: ReviewImageTileLoader.tileMaxPx))

        let postPruneMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postPruneMetrics.relativeVersionCount, 0)
        XCTAssertEqual(postPruneMetrics.reverseIndexBucketCount, 0)
        XCTAssertEqual(postPruneMetrics.reverseIndexTotalKeyCount, 0)
    }

    func testReverseIndexCleanupAt512EntryCapAndPurge() throws {
        let dbURL = tempDir.appending(component: "image_cache_cap.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let pngData = try makePNGData(seed: 7)
        let fm = FileManager.default
        let imagesDir = store.attachmentsDirectoryURL.appending(component: "images", directoryHint: .isDirectory)
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        // Populate exactly 512 distinct relative keys and canonical files
        for idx in 0..<512 {
            let fileName = String(format: "cap_%04d.png", idx)
            let fileURL = imagesDir.appending(component: fileName, directoryHint: .notDirectory)
            try pngData.write(to: fileURL, options: [.atomic])
            let relPath = "attachments/images/\(fileName)"
            XCTAssertNotNil(store.loadImage(forRelativePath: relPath, maxPixelSize: 64))
        }

        let atCapMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(atCapMetrics.relativeVersionCount, 512)
        XCTAssertEqual(atCapMetrics.reverseIndexBucketCount, 512)
        XCTAssertEqual(atCapMetrics.reverseIndexTotalKeyCount, 512)

        // Updating an existing key at cap must not reset the cache or leak reverse-index entries
        XCTAssertNotNil(store.loadImage(forRelativePath: "attachments/images/cap_0000.png", maxPixelSize: 64))
        let updatedAtCapMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(updatedAtCapMetrics.relativeVersionCount, 512)
        XCTAssertEqual(updatedAtCapMetrics.reverseIndexBucketCount, 512)
        XCTAssertEqual(updatedAtCapMetrics.reverseIndexTotalKeyCount, 512)

        // Inserting the 513th distinct key resets both relativeVersionCache and relativeKeysByCanonicalPath
        let overflowName = "cap_0512.png"
        let overflowURL = imagesDir.appending(component: overflowName, directoryHint: .notDirectory)
        try pngData.write(to: overflowURL, options: [.atomic])
        let overflowRelPath = "attachments/images/\(overflowName)"
        XCTAssertNotNil(store.loadImage(forRelativePath: overflowRelPath, maxPixelSize: 64))

        let postResetMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postResetMetrics.relativeVersionCount, 1)
        XCTAssertEqual(postResetMetrics.reverseIndexBucketCount, 1)
        XCTAssertEqual(postResetMetrics.reverseIndexTotalKeyCount, 1)

        // Invalidating the surviving overflow entry clears the reverse index completely
        store.invalidateCachedImageKeys(forAbsolutePath: overflowURL.path(percentEncoded: false), relativePath: overflowRelPath)
        let postInvalidateMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postInvalidateMetrics.relativeVersionCount, 0)
        XCTAssertEqual(postInvalidateMetrics.reverseIndexBucketCount, 0)
        XCTAssertEqual(postInvalidateMetrics.reverseIndexTotalKeyCount, 0)

        // Re-populate and verify purgeAllMemoryCaches clears all maps
        XCTAssertNotNil(store.loadImage(forRelativePath: overflowRelPath, maxPixelSize: 64))
        AttachmentStore.purgeAllMemoryCaches()
        let postPurgeMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postPurgeMetrics.pathVersionCount, 0)
        XCTAssertEqual(postPurgeMetrics.relativeVersionCount, 0)
        XCTAssertEqual(postPurgeMetrics.reverseIndexBucketCount, 0)
        XCTAssertEqual(postPurgeMetrics.reverseIndexTotalKeyCount, 0)
    }

    func testPathVersionCacheBoundary511DoesNotSelfEvictRawPath() throws {
        let pngData = try makePNGData(seed: 19)
        let fm = FileManager.default
        let canonicalRoot = tempDir.resolvingSymlinksInPath()
        let imagesDir = canonicalRoot.appending(component: "boundary_511", directoryHint: .isDirectory)
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        // Populate exactly 511 distinct canonical pathVersionCache entries (rawPath == canonical).
        for idx in 0..<511 {
            let fileURL = imagesDir.appending(component: String(format: "b_%04d.png", idx), directoryHint: .notDirectory)
            try pngData.write(to: fileURL, options: [.atomic])
            XCTAssertNotNil(AttachmentStore.loadImage(atPath: fileURL.path(percentEncoded: false), maxPixelSize: 32))
        }
        XCTAssertEqual(AttachmentStore.imageVersionCacheMetrics().pathVersionCount, 511)

        // Insert a 2-key pair (symlink rawPath != canonical) at count 511:
        // cache must reset once before inserting the pair so BOTH rawPath and canonical survive.
        let targetURL = imagesDir.appending(component: "target_512.png", directoryHint: .notDirectory)
        try pngData.write(to: targetURL, options: [.atomic])
        let symlinkURL = imagesDir.appending(component: "alias_512.png", directoryHint: .notDirectory)
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)
        XCTAssertNotEqual(symlinkURL.path(percentEncoded: false), targetURL.path(percentEncoded: false))

        XCTAssertNotNil(AttachmentStore.loadImage(atPath: symlinkURL.path(percentEncoded: false), maxPixelSize: 32))
        XCTAssertEqual(AttachmentStore.imageVersionCacheMetrics().pathVersionCount, 2)
        XCTAssertNotNil(
            AttachmentStore.cachedImage(atPath: symlinkURL.path(percentEncoded: false), maxPixelSize: 32),
            "rawPath must not be self-evicted when inserting (rawPath, canonical) pair at count 511"
        )
        XCTAssertNotNil(
            AttachmentStore.cachedImage(atPath: targetURL.path(percentEncoded: false), maxPixelSize: 32),
            "canonical path must also remain cached"
        )
    }

    @MainActor
    func testReviewImageTileSkipsDetachedRevalidationOnWarmHitsAndReloadsOnRetryOrInvalidation() async throws {
        let dbURL = tempDir.appending(component: "review_tile_warm_hit.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let pngData = try makePNGData(seed: 99)
        let relPath = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        let absURL = try XCTUnwrap(store.resolveAbsoluteURL(forRelativePath: relPath))

        let detachedCounter = OSAllocatedUnfairLock(initialState: 0)
        let countDetached: @Sendable () -> Void = {
            detachedCounter.withLock { $0 += 1 }
        }

        // 1. Cold miss spawns exactly 1 detached load and populates warm cache
        let coldRes = await ReviewImageTileLoader.resolveImageLoad(
            targetPath: absURL.path(percentEncoded: false),
            currentLoadedPath: nil,
            currentLoadedImage: nil,
            reloadNonce: 0,
            onDetachedLoadAttempt: countDetached
        )
        XCTAssertTrue(coldRes.didSpawnDetachedLoad)
        XCTAssertFalse(coldRes.wasWarmHit)
        XCTAssertTrue(coldRes.didAttemptLoad)
        XCTAssertNotNil(coldRes.image)
        XCTAssertEqual(detachedCounter.withLock { $0 }, 1)

        // 2. Warm cache hits with reloadNonce == 0 spawn 0 detached tasks
        let warmIterations = 50
        for _ in 0..<warmIterations {
            let warmRes = await ReviewImageTileLoader.resolveImageLoad(
                targetPath: absURL.path(percentEncoded: false),
                currentLoadedPath: nil,
                currentLoadedImage: nil,
                reloadNonce: 0,
                onDetachedLoadAttempt: countDetached
            )
            XCTAssertFalse(warmRes.didSpawnDetachedLoad)
            XCTAssertTrue(warmRes.wasWarmHit)
            XCTAssertTrue(warmRes.didAttemptLoad)
            XCTAssertNotNil(warmRes.image)
        }
        let warmSpawns = detachedCounter.withLock { $0 } - 1
        XCTAssertEqual(warmSpawns, 0, "Warm cache hits with reloadNonce == 0 must spawn 0 detached tasks")

        // 3. Explicit retry (reloadNonce > 0) still runs detached load even if warm
        let retryRes = await ReviewImageTileLoader.resolveImageLoad(
            targetPath: absURL.path(percentEncoded: false),
            currentLoadedPath: absURL.path(percentEncoded: false),
            currentLoadedImage: coldRes.image,
            reloadNonce: 1,
            onDetachedLoadAttempt: countDetached
        )
        XCTAssertTrue(retryRes.didSpawnDetachedLoad)
        XCTAssertTrue(retryRes.didAttemptLoad)
        XCTAssertNotNil(retryRes.image)
        XCTAssertEqual(detachedCounter.withLock { $0 }, 2)

        // 4. After AttachmentStore invalidation, warm hit misses and spawns 1 detached reload
        _ = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        let postInvalidationRes = await ReviewImageTileLoader.resolveImageLoad(
            targetPath: absURL.path(percentEncoded: false),
            currentLoadedPath: nil,
            currentLoadedImage: nil,
            reloadNonce: 0,
            didCheckWarmCache: true,
            onDetachedLoadAttempt: countDetached
        )
        XCTAssertTrue(postInvalidationRes.didSpawnDetachedLoad)
        XCTAssertFalse(postInvalidationRes.wasWarmHit)
        XCTAssertNotNil(postInvalidationRes.image)
        XCTAssertEqual(detachedCounter.withLock { $0 }, 3)

        print(
            String(
                format: "[ReviewImageTileBench] warmMounts=%d baselineDetachedTasks=%d afterDetachedTasks=%d",
                warmIterations, warmIterations, warmSpawns
            )
        )
    }

    func testInvalidateCachedImageKeysLockHoldTimeBenchmark() throws {
        let dbURL = tempDir.appending(component: "invalidate_lock_bench.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path(percentEncoded: false))
        let pngData = try makePNGData(seed: 123)
        let fm = FileManager.default
        let imagesDir = store.attachmentsDirectoryURL.appending(component: "images", directoryHint: .isDirectory)
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let entryCount = 450
        let aliasProbeCount = 3
        var targetFiles: [(absPath: String, relPath: String)] = []
        targetFiles.reserveCapacity(entryCount)
        for idx in 0..<entryCount {
            let fileName = String(format: "bench_%04d.png", idx)
            let fileURL = imagesDir.appending(component: fileName, directoryHint: .notDirectory)
            try pngData.write(to: fileURL, options: [.atomic])
            let relPath = "attachments/images/\(fileName)"
            XCTAssertNotNil(store.loadImage(forRelativePath: relPath, maxPixelSize: 64))
            if idx < aliasProbeCount {
                XCTAssertNotNil(store.loadImage(forRelativePath: "data/\(relPath)", maxPixelSize: 64))
            }
            targetFiles.append((absPath: fileURL.path(percentEncoded: false), relPath: relPath))
        }
        let preMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(preMetrics.relativeVersionCount, entryCount + aliasProbeCount)
        XCTAssertEqual(preMetrics.reverseIndexBucketCount, entryCount)
        XCTAssertEqual(preMetrics.reverseIndexTotalKeyCount, entryCount + aliasProbeCount)

        // Measure pre-change baseline: holding lock across symlink resolution + O(N) dictionary filter
        let iterations = 120
        var tempDirKey = tempDir.path(percentEncoded: false)
        while tempDirKey.count > 1 && tempDirKey.hasSuffix("/") {
            tempDirKey.removeLast()
        }
        var baselineCache: [String: String] = [:]
        baselineCache.reserveCapacity(entryCount)
        for entry in targetFiles {
            let canonical = URL(filePath: entry.absPath, directoryHint: .notDirectory).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
            baselineCache["\(tempDirKey)|\(entry.relPath)"] = "\(canonical)|1700000000000|64"
        }
        let baselineLock = NSLock()
        let clock = ContinuousClock()
        var baselineLockHold: Duration = .zero
        for idx in 0..<iterations {
            let entry = targetFiles[idx]
            let elapsed = clock.measure {
                baselineLock.withLock {
                    let url = URL(filePath: entry.absPath, directoryHint: .notDirectory).standardizedFileURL
                    _ = fm.fileExists(atPath: url.path(percentEncoded: false))
                    let canonical = url.resolvingSymlinksInPath().path(percentEncoded: false)
                    let prefix = canonical + "|"
                    baselineCache.removeValue(forKey: "\(tempDirKey)|\(entry.relPath)")
                    baselineCache = baselineCache.filter { !$0.value.hasPrefix(prefix) }
                }
            }
            if elapsed > .zero {
                baselineLockHold += elapsed
            }
        }
        let baselineComponents = baselineLockHold.components
        let baselineLockHoldMs = (Double(baselineComponents.seconds) + Double(baselineComponents.attoseconds) * 1e-18) * 1000.0

        // Measure post-change lock hold time: symlink resolution outside lock + O(1) reverse-index removal inside lock
        var afterLockHoldNs: UInt64 = 0
        for idx in 0..<iterations {
            let entry = targetFiles[idx]
            afterLockHoldNs &+= store.invalidateCachedImageKeysMeasuringLockHoldNs(
                forAbsolutePath: entry.absPath,
                relativePath: entry.relPath
            )
        }
        let afterLockHoldMs = Double(afterLockHoldNs) / 1_000_000.0

        // Verify exact O(1) reverse-index cleanup (including multi-key alias buckets) and that surviving entries remain warm
        for idx in 0..<aliasProbeCount {
            let entry = targetFiles[idx]
            XCTAssertNil(store.cachedImage(forRelativePath: entry.relPath, maxPixelSize: 64))
            XCTAssertNil(store.cachedImage(forRelativePath: "data/\(entry.relPath)", maxPixelSize: 64))
        }
        let surviving = targetFiles[entryCount - 1]
        XCTAssertNotNil(store.cachedImage(forRelativePath: surviving.relPath, maxPixelSize: 64))
        let postMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postMetrics.relativeVersionCount, entryCount - iterations)
        XCTAssertEqual(postMetrics.reverseIndexBucketCount, entryCount - iterations)
        XCTAssertEqual(postMetrics.reverseIndexTotalKeyCount, entryCount - iterations)
        XCTAssertGreaterThan(afterLockHoldNs, 0)

        print(
            String(
                format: "[AttachmentStoreInvalidateBench] entries=%d iterations=%d baselineLockHoldMs=%.3f afterLockHoldMs=%.3f",
                entryCount, iterations, baselineLockHoldMs, afterLockHoldMs
            )
        )
    }

    func testDirectoryHintIsDirectoryConfinementAndCacheInvalidation() throws {
        let fm = FileManager.default
        let dbURL = tempDir.appending(component: "dir_hint_confinement.db", directoryHint: .notDirectory)
        let explicitAttachmentsDir = URL(
            filePath: tempDir.appending(component: "attachments", directoryHint: .isDirectory).path(percentEncoded: false),
            directoryHint: .isDirectory
        )
        try fm.createDirectory(at: explicitAttachmentsDir, withIntermediateDirectories: true)
        XCTAssertTrue(
            explicitAttachmentsDir.path(percentEncoded: false).hasSuffix("/"),
            "Expected directoryHint: .isDirectory URL to preserve trailing slash in path(percentEncoded: false)"
        )

        let store = AttachmentStore(
            databasePath: dbURL.path(percentEncoded: false),
            attachmentsDirectoryURL: explicitAttachmentsDir
        )
        let pngData = try makePNGData(seed: 77)
        let relPath = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        XCTAssertFalse(relPath.contains("//"), "Canonical relative path must not contain double slashes")

        let resolvedURL = try XCTUnwrap(store.existingFileURL(forRelativePath: relPath))
        XCTAssertTrue(fm.fileExists(atPath: resolvedURL.path(percentEncoded: false)))
        XCTAssertNotNil(store.existingFileURL(forRelativePath: resolvedURL.path(percentEncoded: false)))

        XCTAssertNil(store.existingFileURL(forRelativePath: explicitAttachmentsDir.path(percentEncoded: false)))
        let outsideFile = tempDir.appending(component: "outside.png", directoryHint: .notDirectory)
        try pngData.write(to: outsideFile, options: [.atomic])
        XCTAssertNil(store.existingFileURL(forRelativePath: outsideFile.path(percentEncoded: false)))
        let escapingSymlink = explicitAttachmentsDir.appending(component: "escape.png", directoryHint: .notDirectory)
        try fm.createSymbolicLink(
            atPath: escapingSymlink.path(percentEncoded: false),
            withDestinationPath: outsideFile.path(percentEncoded: false)
        )
        XCTAssertNil(store.existingFileURL(forRelativePath: escapingSymlink.path(percentEncoded: false)))

        let aliasRelPath = "data/\(relPath)"
        XCTAssertNotNil(store.loadImage(forRelativePath: relPath, maxPixelSize: 64))
        XCTAssertNotNil(store.loadImage(forRelativePath: aliasRelPath, maxPixelSize: 64))
        XCTAssertNotNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: 64))
        XCTAssertNotNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: 64))

        let warmMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(warmMetrics.relativeVersionCount, 2)
        XCTAssertEqual(warmMetrics.reverseIndexBucketCount, 1)
        XCTAssertEqual(warmMetrics.reverseIndexTotalKeyCount, 2)

        store.invalidateCachedImageKeys(
            forAbsolutePath: resolvedURL.path(percentEncoded: false),
            relativePath: relPath
        )
        XCTAssertNil(store.cachedImage(forRelativePath: relPath, maxPixelSize: 64))
        XCTAssertNil(store.cachedImage(forRelativePath: aliasRelPath, maxPixelSize: 64))
        let postMetrics = AttachmentStore.imageVersionCacheMetrics()
        XCTAssertEqual(postMetrics.relativeVersionCount, 0)
        XCTAssertEqual(postMetrics.reverseIndexBucketCount, 0)
        XCTAssertEqual(postMetrics.reverseIndexTotalKeyCount, 0)
    }
}
#endif
