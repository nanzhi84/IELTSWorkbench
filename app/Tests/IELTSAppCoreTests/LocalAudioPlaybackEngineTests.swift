import Foundation
import XCTest
import IELTSViews

final class LocalAudioPlaybackEngineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-audio-engine-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    /// Generates a tiny valid 16-bit mono PCM silent WAV file in temp storage (zero repo binary assets).
    private func writeSilentWAV(to url: URL, sampleRate: UInt32 = 8000, durationSeconds: Double = 0.5) throws {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = UInt32(max(1, Int((Double(sampleRate) * durationSeconds).rounded())))
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = sampleCount * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendASCII(_ str: String) { data.append(contentsOf: str.utf8) }
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(chunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16)) // PCM subchunk size
        appendLE(UInt16(1))  // PCM format
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        appendASCII("data")
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))

        try data.write(to: url, options: .atomic)
    }

    func testValidateLocalFileHandlesMissingDirectoryEmptyAndValidWAV() throws {
        XCTAssertEqual(LocalAudioPlaybackEngine.validateLocalFile(nil), .missing)

        let missingURL = tempDir.appendingPathComponent("does_not_exist.wav")
        XCTAssertEqual(LocalAudioPlaybackEngine.validateLocalFile(missingURL), .missing)

        if case .emptyOrDirectory(let msg) = LocalAudioPlaybackEngine.validateLocalFile(tempDir) {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Directory URL should fail validation with .emptyOrDirectory")
        }

        let emptyURL = tempDir.appendingPathComponent("empty.wav")
        try Data().write(to: emptyURL)
        if case .emptyOrDirectory(let msg) = LocalAudioPlaybackEngine.validateLocalFile(emptyURL) {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Zero-byte file should fail validation with .emptyOrDirectory")
        }

        let validURL = tempDir.appendingPathComponent("valid.wav")
        try writeSilentWAV(to: validURL, durationSeconds: 0.5)
        XCTAssertEqual(LocalAudioPlaybackEngine.validateLocalFile(validURL), .valid(validURL))
    }

    @MainActor
    func testCorruptAudioFileReportsErrorWithoutCrashing() async throws {
        let corruptURL = tempDir.appendingPathComponent("corrupt.wav")
        try Data("NOT_A_VALID_AUDIO_STREAM_0123456789".utf8).write(to: corruptURL)
        XCTAssertEqual(LocalAudioPlaybackEngine.validateLocalFile(corruptURL), .valid(corruptURL))

        let engine = LocalAudioPlaybackEngine()
        defer {
            engine.resetGenerationsAndTasks()
            engine.cleanupBox.cleanupOnMain()
            engine.clearPlayerReference()
        }

        let session = engine.preparePlayer(for: corruptURL)
        let exp = expectation(description: "Corrupt audio triggers unplayable or decode error")
        var didFulfill = false
        var receivedError: String?

        engine.startDurationValidation(
            for: session,
            isStillCurrent: { true },
            onDurationLoaded: { _ in
                XCTFail("Corrupt audio should not report a valid playable duration")
            },
            onUnplayable: { msg in
                receivedError = msg
                if !didFulfill { didFulfill = true; exp.fulfill() }
            },
            onDecodeError: { msg in
                receivedError = msg
                if !didFulfill { didFulfill = true; exp.fulfill() }
            }
        )

        await fulfillment(of: [exp], timeout: 5.0)
        XCTAssertNotNil(receivedError)
        XCTAssertFalse(receivedError?.isEmpty ?? true)
    }

    @MainActor
    func testSeekClampingAndValidWAVLoadAndExactSeek() async throws {
        let engine = LocalAudioPlaybackEngine()
        defer {
            engine.resetGenerationsAndTasks()
            engine.cleanupBox.cleanupOnMain()
            engine.clearPlayerReference()
        }

        // Pure clamping edge cases
        XCTAssertEqual(engine.clampTime(-10.0, duration: 30.0), 0.0)
        XCTAssertEqual(engine.clampTime(45.0, duration: 30.0), 30.0)
        XCTAssertEqual(engine.clampTime(12.5, duration: 30.0), 12.5)
        XCTAssertEqual(engine.clampTime(.nan, duration: 30.0), 0.0)
        XCTAssertEqual(engine.clampTime(.infinity, duration: 30.0), 0.0)
        XCTAssertEqual(engine.clampTime(-.infinity, duration: 30.0), 0.0)
        XCTAssertEqual(engine.clampTime(8.0, duration: 0.0), 8.0)

        engine.updateClocks(-5.0)
        XCTAssertEqual(engine.currentTime, 0.0)
        XCTAssertEqual(engine.wholeSecondState.displayedSecond, 0)

        engine.updateClocks(4.7)
        XCTAssertEqual(engine.currentTime, 4.7, accuracy: 0.001)
        XCTAssertEqual(engine.wholeSecondState.displayedSecond, 4)

        // Real silent WAV load + duration validation + exact seek
        let wavURL = tempDir.appendingPathComponent("silent_half_sec.wav")
        try writeSilentWAV(to: wavURL, sampleRate: 8000, durationSeconds: 0.5)
        let session = engine.preparePlayer(for: wavURL)

        let durExp = expectation(description: "Valid silent WAV loads duration")
        var loadedDuration: Double = 0
        engine.startDurationValidation(
            for: session,
            isStillCurrent: { true },
            onDurationLoaded: { secs in
                loadedDuration = secs
                durExp.fulfill()
            },
            onUnplayable: { msg in XCTFail("Valid WAV reported unplayable: \(msg)") },
            onDecodeError: { msg in XCTFail("Valid WAV decode error: \(msg)") }
        )
        await fulfillment(of: [durExp], timeout: 5.0)
        XCTAssertEqual(loadedDuration, 0.5, accuracy: 0.05)

        let clampedTarget = engine.clampTime(0.25, duration: loadedDuration)
        XCTAssertEqual(clampedTarget, 0.25, accuracy: 0.001)

        let seekExp = expectation(description: "Exact seek completes cleanly")
        engine.performExactSeek(to: clampedTarget) {
            seekExp.fulfill()
        }
        await fulfillment(of: [seekExp], timeout: 5.0)
        XCTAssertFalse(engine.isSeeking)
        XCTAssertEqual(engine.resolvedPlaybackPositionSeconds(duration: loadedDuration), 0.25, accuracy: 0.1)
    }

    @MainActor
    func testPlaybackRateClampingAndPersistenceRoundTrip() {
        let supported: [Float] = [0.75, 1.0, 1.25, 1.5]
        let testKey = "ielts.tests.playbackRate.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        XCTAssertEqual(LocalAudioPlaybackEngine.closestRate(0.2, in: supported), 0.75)
        XCTAssertEqual(LocalAudioPlaybackEngine.closestRate(3.0, in: supported), 1.5)
        XCTAssertEqual(LocalAudioPlaybackEngine.closestRate(1.2, in: supported), 1.25)
        XCTAssertEqual(LocalAudioPlaybackEngine.closestRate(.nan, in: supported), 1.0)
        XCTAssertEqual(LocalAudioPlaybackEngine.closestRate(.infinity, in: supported), 1.0)

        XCTAssertEqual(
            LocalAudioPlaybackEngine.loadPersistedRate(defaultsKey: testKey, supportedRates: supported, fallback: 1.0),
            1.0
        )

        LocalAudioPlaybackEngine.persistRate(1.25, defaultsKey: testKey)
        XCTAssertEqual(
            LocalAudioPlaybackEngine.loadPersistedRate(defaultsKey: testKey, supportedRates: supported),
            1.25
        )

        // Out-of-range persisted value clamps cleanly on load
        UserDefaults.standard.set(9.9, forKey: testKey)
        XCTAssertEqual(
            LocalAudioPlaybackEngine.loadPersistedRate(defaultsKey: testKey, supportedRates: supported),
            1.5
        )
    }

    @MainActor
    func testPauseStopAndTeardownAreIdempotent() throws {
        let wavURL = tempDir.appendingPathComponent("teardown_test.wav")
        try writeSilentWAV(to: wavURL, durationSeconds: 0.3)

        let engine = LocalAudioPlaybackEngine()
        let session = engine.preparePlayer(for: wavURL)
        let gen0 = session.generation
        XCTAssertNotNil(engine.player)

        engine.scheduleThrottledScrubSeek(to: 0.1)
        engine.player?.pause()
        engine.player?.pause()

        // Repeated teardown & cleanup sequence must be fully idempotent
        for _ in 0..<3 {
            engine.resetGenerationsAndTasks()
            engine.cleanupBox.cleanupOnMain()
            engine.clearPlayerReference()
            engine.cancelPendingSeek()
            engine.cancelPendingScrub()
        }

        XCTAssertNil(engine.player)
        XCTAssertNil(engine.cleanupBox.player)
        XCTAssertFalse(engine.isSeeking)
        XCTAssertNil(engine.pendingScrubTargetSeconds)
        XCTAssertEqual(engine.playerGeneration, gen0 + 3)
    }

    @MainActor
    func testStartPreparePlayerValidatesAndBuildsOffMainActor() async throws {
        let wavURL = tempDir.appendingPathComponent("async_prepare.wav")
        try writeSilentWAV(to: wavURL, sampleRate: 8000, durationSeconds: 0.5)

        let engine = LocalAudioPlaybackEngine()
        defer {
            engine.resetGenerationsAndTasks()
            engine.clearPlayerReference()
            engine.cleanupBox.cleanupOnMain()
        }

        let prepExp = expectation(description: "Async player preparation completes on MainActor")
        var preparedSession: LocalAudioPlaybackSession?
        engine.startPreparePlayer(for: wavURL) { result in
            if case .ready(let session) = result {
                preparedSession = session
            } else {
                XCTFail("Expected valid WAV to prepare cleanly")
            }
            prepExp.fulfill()
        }

        XCTAssertNil(engine.player, "startPreparePlayer should not construct AVPlayer synchronously on MainActor")

        await fulfillment(of: [prepExp], timeout: 5.0)
        let session = try XCTUnwrap(preparedSession)
        XCTAssertTrue(engine.player === session.player)
        XCTAssertTrue(engine.cleanupBox.player === session.player)
        XCTAssertEqual(session.asset.url, wavURL)

        let durExp = expectation(description: "Prepared session loads duration")
        var loadedDuration: Double = 0
        engine.startDurationValidation(
            for: session,
            isStillCurrent: { true },
            onDurationLoaded: { secs in
                loadedDuration = secs
                durExp.fulfill()
            },
            onUnplayable: { msg in XCTFail("Unexpected unplayable: \(msg)") },
            onDecodeError: { msg in XCTFail("Unexpected decode error: \(msg)") }
        )
        await fulfillment(of: [durExp], timeout: 5.0)
        XCTAssertEqual(loadedDuration, 0.5, accuracy: 0.05)
    }

    @MainActor
    func testStartPreparePlayerReportsInvalidFilesAsync() async throws {
        let engine = LocalAudioPlaybackEngine()
        defer {
            engine.resetGenerationsAndTasks()
            engine.clearPlayerReference()
            engine.cleanupBox.cleanupOnMain()
        }

        let missingExp = expectation(description: "Missing file reports .missing")
        var missingValidation: LocalAudioFileValidation?
        engine.startPreparePlayer(for: tempDir.appendingPathComponent("nonexistent.wav")) { result in
            if case .invalid(let validation) = result {
                missingValidation = validation
            } else {
                XCTFail("Expected missing file to fail validation")
            }
            missingExp.fulfill()
        }
        await fulfillment(of: [missingExp], timeout: 5.0)
        XCTAssertEqual(missingValidation, .missing)
        XCTAssertNil(engine.player)

        let emptyURL = tempDir.appendingPathComponent("empty_async.wav")
        try Data().write(to: emptyURL)
        let emptyExp = expectation(description: "Empty file reports .emptyOrDirectory")
        var isEmptyFailure = false
        engine.startPreparePlayer(for: emptyURL) { result in
            if case .invalid(.emptyOrDirectory(let message)) = result {
                isEmptyFailure = !message.isEmpty
            } else {
                XCTFail("Expected zero-byte file to fail with .emptyOrDirectory")
            }
            emptyExp.fulfill()
        }
        await fulfillment(of: [emptyExp], timeout: 5.0)
        XCTAssertTrue(isEmptyFailure)
        XCTAssertNil(engine.player)
    }

    @MainActor
    func testStartPreparePlayerCancelsStaleGenerationOnRapidSwitch() async throws {
        let wav1 = tempDir.appendingPathComponent("rapid_1.wav")
        let wav2 = tempDir.appendingPathComponent("rapid_2.wav")
        try writeSilentWAV(to: wav1, durationSeconds: 0.3)
        try writeSilentWAV(to: wav2, durationSeconds: 0.4)

        let engine = LocalAudioPlaybackEngine()
        defer {
            engine.resetGenerationsAndTasks()
            engine.clearPlayerReference()
            engine.cleanupBox.cleanupOnMain()
        }

        var staleCompletionCalled = false
        engine.startPreparePlayer(for: wav1) { _ in
            staleCompletionCalled = true
        }

        engine.resetGenerationsAndTasks()
        let latestExp = expectation(description: "Latest generation preparation completes")
        var latestSession: LocalAudioPlaybackSession?
        engine.startPreparePlayer(for: wav2) { result in
            if case .ready(let session) = result {
                latestSession = session
            } else {
                XCTFail("Expected second track preparation to succeed")
            }
            latestExp.fulfill()
        }

        await fulfillment(of: [latestExp], timeout: 5.0)
        try? await Task.sleep(for: .milliseconds(50), clock: .suspending)

        XCTAssertFalse(staleCompletionCalled, "Stale preparation callback must not fire after generation reset")
        let session = try XCTUnwrap(latestSession)
        XCTAssertEqual(session.asset.url, wav2)
        XCTAssertTrue(engine.player === session.player)
        XCTAssertTrue(engine.cleanupBox.player === session.player)
    }
}
