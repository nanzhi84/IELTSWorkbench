import AVFoundation
import Foundation
import XCTest
import IELTSData
import IELTSViews
import os

final class LocalAudioRecorderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-local-audio-recorder-tests-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - Helpers

    private func makeSineBuffer(
        format: AVAudioFormat,
        frames: AVAudioFrameCount,
        amplitude: Float = 0.35
    ) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let chCount = Int(format.channelCount)
        let n = Int(frames)
        let omega = 2.0 * Double.pi * 440.0 / format.sampleRate

        if let fData = buffer.floatChannelData {
            if format.isInterleaved {
                let dst = fData[0]
                for i in 0..<n {
                    let sample = Float(sin(omega * Double(i))) * amplitude
                    for c in 0..<chCount {
                        dst[i * chCount + c] = sample
                    }
                }
            } else {
                for c in 0..<chCount {
                    let dst = fData[c]
                    for i in 0..<n {
                        dst[i] = Float(sin(omega * Double(i))) * amplitude
                    }
                }
            }
        } else if let i16Data = buffer.int16ChannelData {
            let scale: Float = 32767.0
            if format.isInterleaved {
                let dst = i16Data[0]
                for i in 0..<n {
                    let sample = Int16(max(-32767, min(32767, Int(Float(sin(omega * Double(i))) * amplitude * scale))))
                    for c in 0..<chCount {
                        dst[i * chCount + c] = sample
                    }
                }
            } else {
                for c in 0..<chCount {
                    let dst = i16Data[c]
                    for i in 0..<n {
                        dst[i] = Int16(max(-32767, min(32767, Int(Float(sin(omega * Double(i))) * amplitude * scale))))
                    }
                }
            }
        }
        return buffer
    }

    private final class MockAudioEngineSession: LocalAudioEngineSession, @unchecked Sendable {
        private struct State {
            var isRunning = false
            var tapBlock: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
            var configChangeHandler: (@MainActor () -> Void)?
            var prepareCount = 0
            var startCount = 0
            var stopCount = 0
            var removeTapCount = 0
            var didStartOnMainThread = false
            var didStopOnMainThread = false
        }

        let inputFormat: AVAudioFormat
        let startDelaySec: TimeInterval
        let stopDelaySec: TimeInterval
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        init(
            inputFormat: AVAudioFormat,
            startDelaySec: TimeInterval = 0,
            stopDelaySec: TimeInterval = 0
        ) {
            self.inputFormat = inputFormat
            self.startDelaySec = startDelaySec
            self.stopDelaySec = stopDelaySec
        }

        var isRunning: Bool {
            lock.withLock { $0.isRunning }
        }

        var startCount: Int {
            lock.withLock { $0.startCount }
        }

        var stopCount: Int {
            lock.withLock { $0.stopCount }
        }

        var removeTapCount: Int {
            lock.withLock { $0.removeTapCount }
        }

        var didStartOnMainThread: Bool {
            lock.withLock { $0.didStartOnMainThread }
        }

        var didStopOnMainThread: Bool {
            lock.withLock { $0.didStopOnMainThread }
        }

        func installTap(
            bufferSize: AVAudioFrameCount,
            format: AVAudioFormat,
            block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) {
            _ = (bufferSize, format)
            lock.withLock { $0.tapBlock = block }
        }

        func removeTap() {
            lock.withLock { state in
                state.tapBlock = nil
                state.removeTapCount += 1
            }
        }

        func prepare() {
            lock.withLock { $0.prepareCount += 1 }
        }

        func start() throws {
            let onMain = Thread.isMainThread
            if startDelaySec > 0 {
                Thread.sleep(forTimeInterval: startDelaySec)
            }
            lock.withLock { state in
                state.isRunning = true
                state.startCount += 1
                state.didStartOnMainThread = onMain
            }
        }

        func stop() {
            let onMain = Thread.isMainThread
            if stopDelaySec > 0 {
                Thread.sleep(forTimeInterval: stopDelaySec)
            }
            lock.withLock { state in
                state.isRunning = false
                state.stopCount += 1
                state.didStopOnMainThread = onMain
            }
        }

        func observeConfigurationChange(handler: @escaping @MainActor () -> Void) -> NSObjectProtocol? {
            lock.withLock { $0.configChangeHandler = handler }
            return nil
        }

        func emitTapBuffer(_ buffer: AVAudioPCMBuffer) {
            let block = lock.withLock { $0.tapBlock }
            guard let block else { return }
            let time = AVAudioTime(sampleTime: 0, atRate: inputFormat.sampleRate)
            block(buffer, time)
        }

        @MainActor
        func triggerConfigurationChange() {
            let handler = lock.withLock { $0.configChangeHandler }
            handler?()
        }
    }

    // MARK: - LocalAudioFileWriter Tests

    func testWriterSteadyStatePoolReuseAndExactM4AOutputEquivalence() throws {
        let quadLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic)!
        let cases: [(label: String, format: AVAudioFormat, chunkCount: Int, poolCap: Int, expectedRate: Double, expectedChannels: Int, expectedScratch: Int)] = [
            (
                "48k_1ch_f32",
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!,
                48,
                64,
                48_000,
                1,
                0
            ),
            (
                "44k1_2ch_i16_interleaved",
                AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!,
                44,
                64,
                44_100,
                2,
                1
            ),
            (
                "96k_4ch_f32_multi",
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 96_000, interleaved: false, channelLayout: quadLayout),
                96,
                128,
                48_000,
                1,
                2
            ),
        ]

        for testCase in cases {
            let fileURL = tempDir.appendingPathComponent("\(testCase.label).m4a")
            let writer = try LocalAudioFileWriter(
                outputURL: fileURL,
                inputFormat: testCase.format,
                poolCapacity: testCase.poolCap,
                defaultBufferFrameCapacity: 1024
            )
            let sampleBuf = makeSineBuffer(format: testCase.format, frames: 1024, amplitude: 0.4)
            for _ in 0..<testCase.chunkCount {
                let res = writer.append(sampleBuf)
                XCTAssertNil(res.newError, "Unexpected write error for \(testCase.label)")
            }

            let summary = writer.close()
            XCTAssertNil(summary.writeErrorMessage, "Unexpected close error for \(testCase.label)")
            XCTAssertEqual(summary.droppedBufferCount, 0, "Expected zero dropped buffers for \(testCase.label)")
            XCTAssertEqual(summary.encodedSampleRate, testCase.expectedRate, accuracy: 1.0)
            XCTAssertEqual(summary.encodedChannelCount, testCase.expectedChannels)

            let expectedInputDuration = Double(testCase.chunkCount * 1024) / testCase.format.sampleRate
            XCTAssertEqual(summary.audioDurationSec, expectedInputDuration, accuracy: 0.08, "Written duration mismatch for \(testCase.label)")

            let readFile = try AVAudioFile(forReading: fileURL)
            let readDuration = Double(readFile.length) / readFile.processingFormat.sampleRate
            XCTAssertEqual(readFile.processingFormat.sampleRate, testCase.expectedRate, accuracy: 1.0)
            XCTAssertEqual(Int(readFile.processingFormat.channelCount), testCase.expectedChannels)
            XCTAssertEqual(readDuration, expectedInputDuration, accuracy: 0.15, "Readable .m4a duration mismatch for \(testCase.label)")

#if DEBUG
            XCTAssertEqual(
                writer.allocatedPoolBufferCountForTesting,
                testCase.poolCap,
                "Expected zero steady-state pool buffer allocations for \(testCase.label)"
            )
            XCTAssertEqual(
                writer.writerScratchAllocationCountForTesting,
                testCase.expectedScratch,
                "Expected zero steady-state scratch buffer allocations for \(testCase.label)"
            )
#endif
        }
    }

    func testWriterPoolOverflowDropsExcessBuffersSafely() throws {
        let quadLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic)!
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 96_000, interleaved: false, channelLayout: quadLayout)
        let fileURL = tempDir.appendingPathComponent("overflow_pool.m4a")
        let writer = try LocalAudioFileWriter(
            outputURL: fileURL,
            inputFormat: format,
            poolCapacity: 1,
            defaultBufferFrameCapacity: 1024
        )

        let buffer = makeSineBuffer(format: format, frames: 1024, amplitude: 0.35)
        for _ in 0..<400 {
            let res = writer.append(buffer)
            XCTAssertNil(res.newError)
        }

        let summary = writer.close()
        XCTAssertNil(summary.writeErrorMessage)
        XCTAssertGreaterThan(summary.writtenFrames, 0)
        XCTAssertGreaterThan(summary.droppedBufferCount, 0, "Expected overflow drops when poolCapacity == 1 under burst load")
        XCTAssertEqual(writer.droppedBufferCount, summary.droppedBufferCount)

        let readFile = try AVAudioFile(forReading: fileURL)
        XCTAssertGreaterThan(readFile.length, 0)
    }

    func testWriterConcurrentAppendAndCloseDrainsCleanly() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let fileURL = tempDir.appendingPathComponent("concurrent_close.m4a")
        let writer = try LocalAudioFileWriter(
            outputURL: fileURL,
            inputFormat: format,
            poolCapacity: 16,
            defaultBufferFrameCapacity: 1024
        )
        let buffer = makeSineBuffer(format: format, frames: 1024, amplitude: 0.3)

        // Pre-seed frames before concurrent close so the file is guaranteed non-empty.
        for _ in 0..<12 {
            let res = writer.append(buffer)
            XCTAssertNil(res.newError)
        }

        let producerGroup = DispatchGroup()
        let producerQueue = DispatchQueue(label: "test.audio.writer.producer", qos: .userInitiated)
        producerGroup.enter()
        producerQueue.async {
            let producerFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let producerBuffer = AVAudioPCMBuffer(pcmFormat: producerFormat, frameCapacity: 1024)!
            producerBuffer.frameLength = 1024
            if let dst = producerBuffer.floatChannelData?[0] {
                let omega = 2.0 * Double.pi * 440.0 / 48_000.0
                for i in 0..<1024 {
                    dst[i] = Float(sin(omega * Double(i))) * 0.3
                }
            }
            for _ in 0..<80 {
                _ = writer.append(producerBuffer)
            }
            producerGroup.leave()
        }

        let summary = writer.close()
        producerGroup.wait()

        // Appending after close must be a safe no-op.
        let afterClose = writer.append(buffer)
        XCTAssertNil(afterClose.newError)
        XCTAssertNil(summary.writeErrorMessage)
        XCTAssertGreaterThanOrEqual(summary.writtenFrames, AVAudioFramePosition(12 * 1024))

        let readFile = try AVAudioFile(forReading: fileURL)
        XCTAssertGreaterThan(readFile.length, 0)
    }

    func testTapThreadAppendP99LatencyUnder48kHz1024FrameBurst() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let fileURL = tempDir.appendingPathComponent("tap_latency_bench.m4a")
        let writer = try LocalAudioFileWriter(
            outputURL: fileURL,
            inputFormat: format,
            poolCapacity: 64,
            defaultBufferFrameCapacity: 1024
        )
        let buffer = makeSineBuffer(format: format, frames: 1024, amplitude: 0.35)

        var latenciesMs: [Double] = []
        latenciesMs.reserveCapacity(64)
        for _ in 0..<64 {
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let res = writer.append(buffer)
            let t1 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            XCTAssertNil(res.newError)
            latenciesMs.append(Double(t1 >= t0 ? (t1 - t0) : 0) / 1_000_000.0)
        }

        let summary = writer.close()
        XCTAssertNil(summary.writeErrorMessage)
        XCTAssertEqual(summary.writtenFrames, AVAudioFramePosition(64 * 1024))

        let sorted = latenciesMs.sorted()
        let p99Index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.99)) - 1)
        let p99Ms = sorted[max(0, p99Index)]
        XCTAssertLessThan(p99Ms, 5.0, "Tap-thread append(_:) p99 latency should stay well under 5 ms (got \(p99Ms) ms)")
    }

    // MARK: - LocalAudioRecorder Async Lifecycle Tests

    @MainActor
    func testCancelImmediatelyAfterStartLeavesNoRunningEngineAndEmitsNoFinishCallback() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let mockSession = MockAudioEngineSession(inputFormat: format, startDelaySec: 0.03, stopDelaySec: 0.02)

        let recorder = LocalAudioRecorder(
            minValidDurationSec: 0.2,
            autoCancelOnLifecycleLoss: false,
            authorizationStatusProviderForTesting: { .authorized },
            engineSessionFactoryForTesting: { mockSession }
        )

        var finishCount = 0
        var telemetryEvents: [LocalAudioRecordingTelemetryEvent] = []
        recorder.onRecordingFinished = { _, _, _ in finishCount += 1 }
        recorder.onTelemetryEvent = { telemetryEvents.append($0) }

        let startT0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        recorder.startRecording(autoStartAfterPermission: false)
        let startMainMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() - startT0) / 1_000_000.0

        let cancelT0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        recorder.cancelRecording(reason: "user_cancelled")
        let cancelMainMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() - cancelT0) / 1_000_000.0

        XCTAssertLessThan(startMainMs, 5.0, "startRecording should not block MainActor (took \(startMainMs) ms)")
        XCTAssertLessThan(cancelMainMs, 5.0, "cancelRecording should not block MainActor (took \(cancelMainMs) ms)")

        await recorder.waitForEngineQueueIdleForTesting()
        try await Task.sleep(for: .milliseconds(25), clock: .suspending)
        await recorder.waitForEngineQueueIdleForTesting()

        XCTAssertFalse(mockSession.isRunning, "AVAudioEngine session must not remain running after immediate cancel")
        XCTAssertEqual(recorder.state, .ready)
        XCTAssertEqual(finishCount, 0, "onRecordingFinished must never fire for a cancelled start")
        XCTAssertTrue(telemetryEvents.contains(where: { $0.stage == .cancelled && $0.reason == "user_cancelled" }))
        XCTAssertFalse(telemetryEvents.contains(where: { $0.stage == .recordingStart }))
        XCTAssertFalse(telemetryEvents.contains(where: { $0.stage == .recorded }))
    }

    @MainActor
    func testAsyncStartFinishAndDiscardStayResponsiveOnMainActorAndProduceValidM4A() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let mockSession = MockAudioEngineSession(inputFormat: format, startDelaySec: 0.025, stopDelaySec: 0.025)

        let recorder = LocalAudioRecorder(
            minValidDurationSec: 0.5,
            autoCancelOnLifecycleLoss: false,
            authorizationStatusProviderForTesting: { .authorized },
            engineSessionFactoryForTesting: { mockSession }
        )

        var telemetryStages: [LocalAudioRecordingTelemetryStage] = []
        let finishedExp = expectation(description: "onRecordingFinished fires")
        var finishedURL: URL?
        var finishedDuration: Double = 0

        recorder.onTelemetryEvent = { telemetryStages.append($0.stage) }
        recorder.onRecordingFinished = { url, duration, _ in
            finishedURL = url
            finishedDuration = duration
            finishedExp.fulfill()
        }

        let startT0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        recorder.startRecording(autoStartAfterPermission: false)
        let startMainMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() - startT0) / 1_000_000.0
        XCTAssertLessThan(startMainMs, 5.0, "startRecording blocked MainActor for \(startMainMs) ms")

        await recorder.waitForEngineQueueIdleForTesting()
        let startDeadline = Date(timeIntervalSinceNow: 2.0)
        while recorder.state != .recording && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10), clock: .suspending)
        }
        XCTAssertEqual(recorder.state, .recording)
        XCTAssertFalse(mockSession.didStartOnMainThread, "Engine start must run off MainActor")

        let tapBuffer = makeSineBuffer(format: format, frames: 1024, amplitude: 0.4)
        for _ in 0..<36 {
            mockSession.emitTapBuffer(tapBuffer)
        }

        let stopT0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        recorder.finishRecording()
        let stopMainMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() - stopT0) / 1_000_000.0
        XCTAssertLessThan(stopMainMs, 5.0, "finishRecording blocked MainActor for \(stopMainMs) ms")

        await fulfillment(of: [finishedExp], timeout: 5.0)
        XCTAssertFalse(mockSession.isRunning)
        XCTAssertFalse(mockSession.didStopOnMainThread, "Engine stop must run off MainActor")
        XCTAssertEqual(recorder.state, .ready)
        XCTAssertEqual(telemetryStages, [.recordingStart, .recorded])

        let recordedURL = try XCTUnwrap(finishedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordedURL.path))
        XCTAssertGreaterThanOrEqual(finishedDuration, 0.5)

        let readFile = try AVAudioFile(forReading: recordedURL)
        XCTAssertEqual(readFile.processingFormat.sampleRate, 48_000, accuracy: 1.0)
        XCTAssertGreaterThan(readFile.length, 0)

        recorder.discardTempFile(recordedURL)
        await recorder.waitForEngineQueueIdleForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordedURL.path))
    }

    @MainActor
    func testStaleFinishCompletionIsDiscardedWhenSupersededByCancel() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let mockSession = MockAudioEngineSession(inputFormat: format, startDelaySec: 0.0, stopDelaySec: 0.04)

        let recorder = LocalAudioRecorder(
            minValidDurationSec: 0.5,
            autoCancelOnLifecycleLoss: false,
            authorizationStatusProviderForTesting: { .authorized },
            engineSessionFactoryForTesting: { mockSession }
        )

        var finishCount = 0
        recorder.onRecordingFinished = { _, _, _ in finishCount += 1 }

        recorder.startRecording(autoStartAfterPermission: false)
        await recorder.waitForEngineQueueIdleForTesting()
        let startDeadline = Date(timeIntervalSinceNow: 2.0)
        while recorder.state != .recording && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10), clock: .suspending)
        }
        XCTAssertEqual(recorder.state, .recording)

        let tapBuffer = makeSineBuffer(format: format, frames: 1024, amplitude: 0.4)
        for _ in 0..<36 {
            mockSession.emitTapBuffer(tapBuffer)
        }

        recorder.finishRecording()
        recorder.cancelRecording(reason: "superseded")

        await recorder.waitForEngineQueueIdleForTesting()
        try await Task.sleep(for: .milliseconds(30), clock: .suspending)
        await recorder.waitForEngineQueueIdleForTesting()

        XCTAssertEqual(finishCount, 0, "Superseded finishRecording completion must not emit onRecordingFinished")
        XCTAssertFalse(mockSession.isRunning)
        XCTAssertEqual(recorder.state, .ready)
    }
}
