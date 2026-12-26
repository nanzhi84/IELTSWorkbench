import AVFoundation
import AppKit
import Combine
import Foundation
import IELTSData
import os

public enum LocalAudioRecorderState: Equatable, Hashable, Sendable {
    case idle, requestingPermission, ready, recording, microphonePermissionDenied
    case error(String)

    public var isRecording: Bool { self == .recording }
    public var isActive: Bool { self == .recording }
    public var isPermissionDenied: Bool { self == .microphonePermissionDenied }
    public var canStartRecording: Bool {
        switch self {
        case .idle, .ready, .error: true
        case .requestingPermission, .recording, .microphonePermissionDenied: false
        }
    }
}

public enum LocalAudioRecordingTelemetryStage: String, Codable, CaseIterable, Hashable, Sendable {
    case authRequest = "auth_request", micDenied = "mic_denied", recordingStart = "recording_start"
    case recorded, tooShort = "too_short", cancelled, error
}

public struct LocalAudioRecordingMetrics: Codable, Equatable, Hashable, Sendable {
    public let runId: String
    public let startMs, stopMs, audioDurationMs: Double?
    public let fileBytes: Int64?
    public let sampleRate: Double?
    public let channelCount: Int?
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        runId: String, startMs: Double? = nil, stopMs: Double? = nil, audioDurationMs: Double? = nil,
        fileBytes: Int64? = nil, sampleRate: Double? = nil, channelCount: Int? = nil,
        errorDomain: String? = nil, errorCode: Int? = nil, errorMessage: String? = nil
    ) {
        (self.runId, self.startMs, self.stopMs, self.audioDurationMs) = (runId, startMs, stopMs, audioDurationMs)
        (self.fileBytes, self.sampleRate, self.channelCount) = (fileBytes, sampleRate, channelCount)
        (self.errorDomain, self.errorCode) = (errorDomain, errorCode)
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = extra
        meta["run_id"] = runId
        if let startMs, startMs.isFinite { meta["start_ms"] = String(format: "%.1f", max(0, startMs)) }
        if let stopMs, stopMs.isFinite { meta["stop_ms"] = String(format: "%.1f", max(0, stopMs)) }
        if let audioDurationMs, audioDurationMs.isFinite { meta["audio_duration_ms"] = String(format: "%.1f", max(0, audioDurationMs)) }
        if let fileBytes { meta["file_bytes"] = "\(max(0, fileBytes))" }
        if let sampleRate, sampleRate.isFinite { meta["sample_rate"] = String(format: "%.0f", max(0, sampleRate)) }
        if let channelCount { meta["channel_count"] = "\(max(0, channelCount))" }
        if let errorDomain, !errorDomain.isEmpty { meta["error_domain"] = errorDomain }
        if let errorCode { meta["error_code"] = "\(errorCode)" }
        if let errorMessage, !errorMessage.isEmpty { meta["error_message"] = errorMessage }
        return meta
    }
}

public struct LocalAudioRecordingTelemetryEvent: Codable, Equatable, Hashable, Sendable {
    public let timestamp, runId: String
    public let stage: LocalAudioRecordingTelemetryStage
    public let reason: String?
    public let startMs, stopMs, audioDurationMs: Double?
    public let fileBytes: Int64?
    public let sampleRate: Double?
    public let channelCount: Int?
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        timestamp: String = ObsTimestamp.nowISO8601(), runId: String, stage: LocalAudioRecordingTelemetryStage,
        reason: String? = nil, startMs: Double? = nil, stopMs: Double? = nil, audioDurationMs: Double? = nil,
        fileBytes: Int64? = nil, sampleRate: Double? = nil, channelCount: Int? = nil,
        errorDomain: String? = nil, errorCode: Int? = nil, errorMessage: String? = nil
    ) {
        (self.timestamp, self.runId, self.stage, self.reason) = (timestamp, runId, stage, reason)
        (self.startMs, self.stopMs, self.audioDurationMs) = (startMs, stopMs, audioDurationMs)
        (self.fileBytes, self.sampleRate, self.channelCount) = (fileBytes, sampleRate, channelCount)
        (self.errorDomain, self.errorCode) = (errorDomain, errorCode)
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public init(
        timestamp: String = ObsTimestamp.nowISO8601(), stage: LocalAudioRecordingTelemetryStage,
        reason: String? = nil, metrics: LocalAudioRecordingMetrics
    ) {
        self.init(
            timestamp: timestamp, runId: metrics.runId, stage: stage, reason: reason,
            startMs: metrics.startMs, stopMs: metrics.stopMs, audioDurationMs: metrics.audioDurationMs,
            fileBytes: metrics.fileBytes, sampleRate: metrics.sampleRate, channelCount: metrics.channelCount,
            errorDomain: metrics.errorDomain, errorCode: metrics.errorCode, errorMessage: metrics.errorMessage
        )
    }

    public var isError: Bool { stage == .micDenied || stage == .error }

    public var durationMs: Int? {
        let raw: Double? = switch stage {
        case .recordingStart: startMs
        case .recorded: stopMs ?? audioDurationMs
        case .tooShort, .cancelled: audioDurationMs
        case .authRequest, .micDenied, .error: audioDurationMs ?? startMs
        }
        guard let raw, raw.isFinite else { return nil }
        return max(0, Int(raw.rounded()))
    }

    public var metrics: LocalAudioRecordingMetrics {
        LocalAudioRecordingMetrics(
            runId: runId, startMs: startMs, stopMs: stopMs, audioDurationMs: audioDurationMs,
            fileBytes: fileBytes, sampleRate: sampleRate, channelCount: channelCount,
            errorDomain: errorDomain, errorCode: errorCode, errorMessage: errorMessage
        )
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = metrics.toObservabilityMeta(extra: extra)
        meta["stage"] = stage.rawValue
        meta["outcome"] = stage.rawValue
        if let reason, !reason.isEmpty { meta["reason"] = reason }
        return meta
    }
}

private enum LocalAudioRecorderError: LocalizedError {
    case noAudioInput, converterCreationFailed, bufferAllocationFailed

    var domain: String { "LocalAudioRecorder" }
    var code: Int {
        switch self {
        case .noAudioInput: -1
        case .converterCreationFailed: -2
        case .bufferAllocationFailed: -3
        }
    }
    var errorDescription: String? {
        switch self {
        case .noAudioInput: "未检测到可用的麦克风输入设备，请检查系统音频输入设置。"
        case .converterCreationFailed: "无法初始化本地音频编码格式转换器，请检查系统麦克风采样率设置。"
        case .bufferAllocationFailed: "无法分配本地音频录制缓冲区。"
        }
    }
}

private final class AudioRecorderTapThrottleGate: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    func shouldEmit(nowNs: UInt64, minIntervalNs: UInt64) -> Bool {
        lock.withLock { lastNs in
            if lastNs == 0 || (nowNs >= lastNs && (nowNs - lastNs) >= minIntervalNs) {
                lastNs = nowNs
                return true
            }
            return false
        }
    }

    func reset() {
        lock.withLock { $0 = 0 }
    }
}

public struct LocalAudioFileCloseSummary: Sendable {
    public let writtenFrames: AVAudioFramePosition
    public let encodedSampleRate: Double
    public let encodedChannelCount: Int
    public let writeErrorDomain: String?
    public let writeErrorCode: Int?
    public let writeErrorMessage: String?
    public let droppedBufferCount: Int

    public init(
        writtenFrames: AVAudioFramePosition,
        encodedSampleRate: Double,
        encodedChannelCount: Int,
        writeErrorDomain: String?,
        writeErrorCode: Int?,
        writeErrorMessage: String?,
        droppedBufferCount: Int = 0
    ) {
        self.writtenFrames = writtenFrames
        self.encodedSampleRate = encodedSampleRate
        self.encodedChannelCount = encodedChannelCount
        self.writeErrorDomain = writeErrorDomain
        self.writeErrorCode = writeErrorCode
        self.writeErrorMessage = writeErrorMessage
        self.droppedBufferCount = droppedBufferCount
    }

    public var audioDurationSec: Double {
        guard writtenFrames > 0 && encodedSampleRate > 0 else { return 0 }
        return Double(writtenFrames) / encodedSampleRate
    }
}

public final class LocalAudioFileWriter: @unchecked Sendable {
    public static let defaultPoolCapacity = 16
    public static let defaultBufferFrameCapacity: AVAudioFrameCount = 4096

    public let outputURL: URL
    public let outputSampleRate: Double
    public let outputChannelCount: Int
    public let poolCapacity: Int

    private let inputSampleRate: Double
    private let writerQueue = DispatchQueue(
        label: "com.ieltsworkbench.local-audio-writer",
        qos: .userInitiated
    )
    private let onWriteError: (@Sendable (String, Int, String) -> Void)?

    private struct SharedState {
        var freeBuffers: [UncheckedSendableBox<AVAudioPCMBuffer>]
        var acceptedInputFrames: AVAudioFramePosition = 0
        var writtenFrames: AVAudioFramePosition = 0
        var droppedBufferCount: Int = 0
        var allocatedPoolBufferCount: Int
        var isClosed = false
        var firstWriteError: (domain: String, code: Int, message: String)?
        var didReportWriteError = false
    }

    private final class WriterQueueState: @unchecked Sendable {
        var audioFile: AVAudioFile?
        var converter: AVAudioConverter?
        let extractMonoFromMultiChannel: Bool
        let monoFormat: AVAudioFormat?
        var monoScratchBuffer: AVAudioPCMBuffer?
        var convertScratchBuffer: AVAudioPCMBuffer?
        var scratchAllocationCount: Int
        var isClosed = false
        var hasWriteError = false

        init(
            audioFile: AVAudioFile,
            converter: AVAudioConverter?,
            extractMonoFromMultiChannel: Bool,
            monoFormat: AVAudioFormat?,
            monoScratchBuffer: AVAudioPCMBuffer?,
            convertScratchBuffer: AVAudioPCMBuffer?,
            scratchAllocationCount: Int
        ) {
            self.audioFile = audioFile
            self.converter = converter
            self.extractMonoFromMultiChannel = extractMonoFromMultiChannel
            self.monoFormat = monoFormat
            self.monoScratchBuffer = monoScratchBuffer
            self.convertScratchBuffer = convertScratchBuffer
            self.scratchAllocationCount = scratchAllocationCount
        }

        func closeOnWriterQueue() {
            guard !isClosed else { return }
            isClosed = true
            converter = nil
            audioFile = nil
            monoScratchBuffer = nil
            convertScratchBuffer = nil
        }
    }

    private let stateLock: OSAllocatedUnfairLock<SharedState>
    private let queueState: WriterQueueState

    public var droppedBufferCount: Int {
        stateLock.withLock { $0.droppedBufferCount }
    }

    public var currentWrittenDurationSec: Double {
        let rate = outputSampleRate
        let frames = stateLock.withLock { $0.writtenFrames }
        return rate > 0 ? Double(frames) / rate : 0
    }

#if DEBUG
    public var allocatedPoolBufferCountForTesting: Int {
        stateLock.withLock { $0.allocatedPoolBufferCount }
    }

    public var writerScratchAllocationCountForTesting: Int {
        writerQueue.sync { queueState.scratchAllocationCount }
    }
#endif

    static func resolvedAACOutputSpec(for inputFormat: AVAudioFormat) -> (sampleRate: Double, channelCount: Int) {
        let supportedRates: [Double] = [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
        let inRate = inputFormat.sampleRate
        let targetRate: Double
        if let exact = supportedRates.first(where: { abs($0 - inRate) <= 1.0 }) {
            targetRate = exact
        } else if inRate > 48_000 {
            targetRate = 48_000
        } else if inRate >= 32_000 {
            targetRate = 44_100
        } else if inRate >= 16_000 {
            targetRate = 24_000
        } else {
            targetRate = 16_000
        }
        let targetChannels = (inputFormat.channelCount == 2) ? 2 : 1
        return (targetRate, targetChannels)
    }

    public init(
        outputURL: URL,
        inputFormat: AVAudioFormat,
        poolCapacity: Int = LocalAudioFileWriter.defaultPoolCapacity,
        defaultBufferFrameCapacity: AVAudioFrameCount = LocalAudioFileWriter.defaultBufferFrameCapacity,
        onWriteError: (@Sendable (String, Int, String) -> Void)? = nil
    ) throws {
        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            throw LocalAudioRecorderError.noAudioInput
        }

        let resolvedPoolCapacity = max(1, poolCapacity)
        let resolvedFrameCapacity = max(256, defaultBufferFrameCapacity)
        let spec = Self.resolvedAACOutputSpec(for: inputFormat)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: spec.sampleRate,
            AVNumberOfChannelsKey: spec.channelCount,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        if spec.sampleRate >= 22_050 {
            settings[AVEncoderBitRateKey] = spec.channelCount == 2 ? 96_000 : 64_000
        }

        let audioFile = try AVAudioFile(
            forWriting: outputURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let processingFormat = audioFile.processingFormat

        let extractMono = inputFormat.channelCount > 2
        let monoFormat: AVAudioFormat?
        let effectiveInputFormat: AVAudioFormat
        if extractMono {
            guard let monoFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw LocalAudioRecorderError.converterCreationFailed
            }
            monoFormat = monoFmt
            effectiveInputFormat = monoFmt
        } else {
            monoFormat = nil
            effectiveInputFormat = inputFormat
        }

        let needsConversion = abs(effectiveInputFormat.sampleRate - processingFormat.sampleRate) > 1.0
            || effectiveInputFormat.channelCount != processingFormat.channelCount
            || effectiveInputFormat.commonFormat != processingFormat.commonFormat
            || effectiveInputFormat.isInterleaved != processingFormat.isInterleaved

        let converter: AVAudioConverter?
        if needsConversion {
            guard let created = AVAudioConverter(from: effectiveInputFormat, to: processingFormat) else {
                throw LocalAudioRecorderError.converterCreationFailed
            }
            converter = created
        } else {
            converter = nil
        }

        var preallocatedPool: [UncheckedSendableBox<AVAudioPCMBuffer>] = []
        preallocatedPool.reserveCapacity(resolvedPoolCapacity)
        for _ in 0..<resolvedPoolCapacity {
            guard let buf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: resolvedFrameCapacity) else {
                throw LocalAudioRecorderError.bufferAllocationFailed
            }
            preallocatedPool.append(UncheckedSendableBox(buf))
        }

        var scratchAllocations = 0
        let monoScratchBuffer: AVAudioPCMBuffer?
        if let monoFormat {
            guard let buf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: resolvedFrameCapacity) else {
                throw LocalAudioRecorderError.bufferAllocationFailed
            }
            monoScratchBuffer = buf
            scratchAllocations += 1
        } else {
            monoScratchBuffer = nil
        }

        let convertScratchBuffer: AVAudioPCMBuffer?
        if converter != nil {
            let ratio = processingFormat.sampleRate / max(1.0, effectiveInputFormat.sampleRate)
            let cap = max(1, AVAudioFrameCount(ceil(Double(resolvedFrameCapacity) * ratio)) + 64)
            guard let buf = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: cap) else {
                throw LocalAudioRecorderError.bufferAllocationFailed
            }
            convertScratchBuffer = buf
            scratchAllocations += 1
        } else {
            convertScratchBuffer = nil
        }

        self.outputURL = outputURL
        self.inputSampleRate = inputFormat.sampleRate
        self.outputSampleRate = processingFormat.sampleRate
        self.outputChannelCount = Int(processingFormat.channelCount)
        self.poolCapacity = resolvedPoolCapacity
        self.onWriteError = onWriteError
        self.stateLock = OSAllocatedUnfairLock(
            initialState: SharedState(
                freeBuffers: preallocatedPool,
                allocatedPoolBufferCount: preallocatedPool.count
            )
        )
        self.queueState = WriterQueueState(
            audioFile: audioFile,
            converter: converter,
            extractMonoFromMultiChannel: extractMono,
            monoFormat: monoFormat,
            monoScratchBuffer: monoScratchBuffer,
            convertScratchBuffer: convertScratchBuffer,
            scratchAllocationCount: scratchAllocations
        )
    }

    public func append(_ buffer: AVAudioPCMBuffer) -> (durationSec: Double, newError: (domain: String, code: Int, message: String)?) {
        let outRate = outputSampleRate
        let inRate = inputSampleRate
        let incomingFrames = buffer.frameLength

        let checkout: (
            boxed: UncheckedSendableBox<AVAudioPCMBuffer>?,
            durationSec: Double,
            newError: (domain: String, code: Int, message: String)?
        ) = stateLock.withLock { state in
            let writtenDur = outRate > 0 ? Double(state.writtenFrames) / outRate : 0
            let acceptedDur = inRate > 0 ? Double(state.acceptedInputFrames) / inRate : 0
            let currentDur = max(writtenDur, acceptedDur)

            if let existingError = state.firstWriteError {
                if !state.didReportWriteError {
                    state.didReportWriteError = true
                    return (nil, currentDur, existingError)
                }
                return (nil, currentDur, nil)
            }

            guard !state.isClosed, incomingFrames > 0 else {
                return (nil, currentDur, nil)
            }

            guard let boxed = state.freeBuffers.popLast() else {
                state.droppedBufferCount += 1
                return (nil, currentDur, nil)
            }

            state.acceptedInputFrames += AVAudioFramePosition(incomingFrames)
            let updatedAcceptedDur = inRate > 0 ? Double(state.acceptedInputFrames) / inRate : 0
            return (boxed, max(writtenDur, updatedAcceptedDur), nil)
        }

        guard let boxed = checkout.boxed else {
            return (checkout.durationSec, checkout.newError)
        }

        if boxed.value.frameCapacity < incomingFrames || !boxed.value.format.isEqual(buffer.format) {
            guard let grown = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: incomingFrames) else {
                let err = LocalAudioRecorderError.bufferAllocationFailed
                let info = (err.domain, err.code, ObsSanitizer.sanitizeText(err.localizedDescription, maxLength: 256))
                let reported: (domain: String, code: Int, message: String)? = stateLock.withLock { state in
                    if !state.isClosed {
                        state.freeBuffers.append(boxed)
                    }
                    if state.firstWriteError == nil {
                        state.firstWriteError = info
                        state.didReportWriteError = true
                        return info
                    }
                    return nil
                }
                return (checkout.durationSec, reported)
            }
            boxed.value = grown
            stateLock.withLock { $0.allocatedPoolBufferCount += 1 }
        }

        guard Self.copyPCMFrames(from: buffer, to: boxed.value) else {
            let err = LocalAudioRecorderError.converterCreationFailed
            let info = (err.domain, err.code, ObsSanitizer.sanitizeText(err.localizedDescription, maxLength: 256))
            let reported: (domain: String, code: Int, message: String)? = stateLock.withLock { state in
                if !state.isClosed {
                    state.freeBuffers.append(boxed)
                }
                if state.firstWriteError == nil {
                    state.firstWriteError = info
                    state.didReportWriteError = true
                    return info
                }
                return nil
            }
            return (checkout.durationSec, reported)
        }

        let qState = queueState
        let lock = stateLock
        let errorHandler = onWriteError
        writerQueue.async {
            defer {
                lock.withLock { state in
                    if !state.isClosed {
                        state.freeBuffers.append(boxed)
                    }
                }
            }

            guard !qState.isClosed, !qState.hasWriteError, let file = qState.audioFile else { return }
            let pooledBuffer = boxed.value
            guard pooledBuffer.frameLength > 0 else { return }

            do {
                let preparedBuffer: AVAudioPCMBuffer
                if qState.extractMonoFromMultiChannel, let monoFmt = qState.monoFormat {
                    preparedBuffer = try Self.extractFirstChannelMonoFloat32(
                        from: pooledBuffer,
                        into: &qState.monoScratchBuffer,
                        monoFormat: monoFmt,
                        allocationCount: &qState.scratchAllocationCount
                    )
                } else {
                    preparedBuffer = pooledBuffer
                }

                let writableBuffer: AVAudioPCMBuffer
                if let converter = qState.converter {
                    writableBuffer = try Self.convertBuffer(
                        preparedBuffer,
                        using: converter,
                        to: file.processingFormat,
                        into: &qState.convertScratchBuffer,
                        allocationCount: &qState.scratchAllocationCount
                    )
                } else {
                    writableBuffer = preparedBuffer
                }

                if writableBuffer.frameLength > 0 {
                    try file.write(from: writableBuffer)
                    let written = AVAudioFramePosition(writableBuffer.frameLength)
                    lock.withLock { $0.writtenFrames += written }
                }
            } catch {
                qState.hasWriteError = true
                let nsErr = error as NSError
                let sanitized = ObsSanitizer.sanitizeText(nsErr.localizedDescription, maxLength: 256)
                let info = (nsErr.domain, nsErr.code, sanitized)
                let isFirst = lock.withLock { state -> Bool in
                    if state.firstWriteError == nil {
                        state.firstWriteError = info
                        return true
                    }
                    return false
                }
                if isFirst {
                    errorHandler?(info.0, info.1, info.2)
                }
            }
        }

        return (checkout.durationSec, nil)
    }

    public func close() -> LocalAudioFileCloseSummary {
        let rate = outputSampleRate
        let channels = outputChannelCount
        stateLock.withLock { $0.isClosed = true }

        writerQueue.sync {
            queueState.closeOnWriterQueue()
        }

        return stateLock.withLock { state in
            state.freeBuffers.removeAll(keepingCapacity: false)
            return LocalAudioFileCloseSummary(
                writtenFrames: state.writtenFrames,
                encodedSampleRate: rate,
                encodedChannelCount: channels,
                writeErrorDomain: state.firstWriteError?.domain,
                writeErrorCode: state.firstWriteError?.code,
                writeErrorMessage: state.firstWriteError?.message,
                droppedBufferCount: state.droppedBufferCount
            )
        }
    }

    private static func copyPCMFrames(from src: AVAudioPCMBuffer, to dst: AVAudioPCMBuffer) -> Bool {
        let frames = src.frameLength
        let frameCount = Int(frames)
        guard frameCount > 0, dst.frameCapacity >= frames else { return false }
        let channelCount = max(1, Int(src.format.channelCount))
        let isInterleaved = src.format.isInterleaved
        dst.frameLength = frames

        if let srcFloat = src.floatChannelData, let dstFloat = dst.floatChannelData {
            if isInterleaved {
                dstFloat[0].update(from: srcFloat[0], count: frameCount * channelCount)
            } else {
                for ch in 0..<channelCount {
                    dstFloat[ch].update(from: srcFloat[ch], count: frameCount)
                }
            }
            return true
        }

        if let srcInt16 = src.int16ChannelData, let dstInt16 = dst.int16ChannelData {
            if isInterleaved {
                dstInt16[0].update(from: srcInt16[0], count: frameCount * channelCount)
            } else {
                for ch in 0..<channelCount {
                    dstInt16[ch].update(from: srcInt16[ch], count: frameCount)
                }
            }
            return true
        }

        if let srcInt32 = src.int32ChannelData, let dstInt32 = dst.int32ChannelData {
            if isInterleaved {
                dstInt32[0].update(from: srcInt32[0], count: frameCount * channelCount)
            } else {
                for ch in 0..<channelCount {
                    dstInt32[ch].update(from: srcInt32[ch], count: frameCount)
                }
            }
            return true
        }

        return false
    }

    private static func extractFirstChannelMonoFloat32(
        from buffer: AVAudioPCMBuffer,
        into scratch: inout AVAudioPCMBuffer?,
        monoFormat: AVAudioFormat,
        allocationCount: inout Int
    ) throws -> AVAudioPCMBuffer {
        let frames = buffer.frameLength
        let monoBuffer: AVAudioPCMBuffer
        if let existing = scratch, existing.frameCapacity >= frames {
            monoBuffer = existing
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frames) else {
                throw LocalAudioRecorderError.bufferAllocationFailed
            }
            scratch = allocated
            allocationCount += 1
            monoBuffer = allocated
        }

        guard let dst = monoBuffer.floatChannelData?[0] else {
            throw LocalAudioRecorderError.bufferAllocationFailed
        }
        monoBuffer.frameLength = frames
        let frameCount = Int(frames)

        if let srcFloat = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let stride = max(1, Int(buffer.format.channelCount))
                let interleaved = srcFloat[0]
                for i in 0..<frameCount {
                    dst[i] = interleaved[i * stride]
                }
            } else {
                dst.update(from: srcFloat[0], count: frameCount)
            }
            return monoBuffer
        }

        if let srcInt16 = buffer.int16ChannelData {
            let scale = Float(1.0 / 32768.0)
            let stride = buffer.format.isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
            let samples = srcInt16[0]
            for i in 0..<frameCount {
                dst[i] = Float(samples[i * stride]) * scale
            }
            return monoBuffer
        }

        if let srcInt32 = buffer.int32ChannelData {
            let scale = Float(1.0 / 2147483648.0)
            let stride = buffer.format.isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
            let samples = srcInt32[0]
            for i in 0..<frameCount {
                dst[i] = Float(samples[i * stride]) * scale
            }
            return monoBuffer
        }

        throw LocalAudioRecorderError.converterCreationFailed
    }

    private static func convertBuffer(
        _ input: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to outputFormat: AVAudioFormat,
        into scratch: inout AVAudioPCMBuffer?,
        allocationCount: inout Int
    ) throws -> AVAudioPCMBuffer {
        let ratio = outputFormat.sampleRate / max(1.0, input.format.sampleRate)
        let capacity = max(1, AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64)
        let outputBuffer: AVAudioPCMBuffer
        if let existing = scratch, existing.frameCapacity >= capacity {
            outputBuffer = existing
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw LocalAudioRecorderError.bufferAllocationFailed
            }
            scratch = allocated
            allocationCount += 1
            outputBuffer = allocated
        }
        outputBuffer.frameLength = 0

        var didSupplyInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error, let conversionError {
            throw conversionError
        }
        return outputBuffer
    }
}

public protocol LocalAudioEngineSession: AnyObject, Sendable {
    var inputFormat: AVAudioFormat { get }
    var isRunning: Bool { get }
    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    )
    func removeTap()
    func prepare()
    func start() throws
    func stop()
    func observeConfigurationChange(handler: @escaping @MainActor () -> Void) -> NSObjectProtocol?
}

private final class LiveAudioEngineSession: LocalAudioEngineSession, @unchecked Sendable {
    private let engine = AVAudioEngine()

    var inputFormat: AVAudioFormat {
        engine.inputNode.outputFormat(forBus: 0)
    }

    var isRunning: Bool {
        engine.isRunning
    }

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block)
    }

    func removeTap() {
        engine.inputNode.removeTap(onBus: 0)
    }

    func prepare() {
        engine.prepare()
    }

    func start() throws {
        try engine.start()
    }

    func stop() {
        engine.stop()
    }

    func observeConfigurationChange(handler: @escaping @MainActor () -> Void) -> NSObjectProtocol? {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
    }
}

private final class RecorderSessionCleanupBox: @unchecked Sendable {
    private struct SyncState {
        var latestGeneration: UInt64 = 0
        var activeWriter: LocalAudioFileWriter?
    }

    let engineQueue = DispatchQueue(
        label: "com.ieltsworkbench.local-audio-recorder.engine",
        qos: .userInitiated
    )
    private let syncStateLock = OSAllocatedUnfairLock<SyncState>(initialState: SyncState())

    // Accessed exclusively on engineQueue.
    var engineSession: (any LocalAudioEngineSession)?
    var activeSessionGeneration: UInt64 = 0
    var hasInstalledTap = false
    var writer: LocalAudioFileWriter?
    var activeTempFileURL: URL?
    var configChangeObserver: NSObjectProtocol?
    var recordingSignpostHandle: ObsSignpostHandle?

    // Accessed exclusively on @MainActor.
    var lifecycleToken: UInt64?

    func setLatestGeneration(_ generation: UInt64) {
        syncStateLock.withLock { $0.latestGeneration = generation }
    }

    func isCurrentGeneration(_ generation: UInt64) -> Bool {
        syncStateLock.withLock { $0.latestGeneration == generation }
    }

    func setActiveWriterSnapshot(_ writer: LocalAudioFileWriter?) {
        syncStateLock.withLock { $0.activeWriter = writer }
    }

    func currentWriterDurationSecSnapshot() -> Double {
        let writer = syncStateLock.withLock { $0.activeWriter }
        return writer?.currentWrittenDurationSec ?? 0
    }

    func stopAudioCaptureOnEngineQueue() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let session = engineSession {
            if hasInstalledTap {
                session.removeTap()
                hasInstalledTap = false
            }
            if session.isRunning {
                session.stop()
            }
        }
        engineSession = nil
    }

    func endRecordingIntervalOnEngineQueue() {
        guard let handle = recordingSignpostHandle else { return }
        recordingSignpostHandle = nil
        _ = handle.end()
    }

    @discardableResult
    func stopAndCloseWriterOnEngineQueue(
        deleteTempFile: Bool,
        fallbackTempFileURL: URL? = nil,
        onlyIfGenerationMatches expectedGeneration: UInt64? = nil
    ) -> LocalAudioFileCloseSummary? {
        if let expectedGeneration, activeSessionGeneration != expectedGeneration {
            if deleteTempFile,
               let fallbackTempFileURL,
               fallbackTempFileURL.isFileURL,
               fallbackTempFileURL != activeTempFileURL {
                try? FileManager.default.removeItem(at: fallbackTempFileURL)
            }
            return nil
        }

        stopAudioCaptureOnEngineQueue()
        activeSessionGeneration = 0
        let currentWriter = writer
        writer = nil
        setActiveWriterSnapshot(nil)
        let summary = currentWriter?.close()
        endRecordingIntervalOnEngineQueue()

        let trackedURL = activeTempFileURL
        activeTempFileURL = nil
        if deleteTempFile {
            if let trackedURL, trackedURL.isFileURL {
                try? FileManager.default.removeItem(at: trackedURL)
            }
            if let fallbackTempFileURL, fallbackTempFileURL.isFileURL, fallbackTempFileURL != trackedURL {
                try? FileManager.default.removeItem(at: fallbackTempFileURL)
            }
        }
        return summary
    }

    func unregisterLifecycleOnMain() {
        guard let token = lifecycleToken else { return }
        lifecycleToken = nil
        MainActor.assumeIsolated {
            ObservabilityLifecycleBridge.shared.unregister(token)
        }
    }
}

@MainActor
public final class LocalAudioRecorderMeterState: ObservableObject {
    @Published public private(set) var inputLevel: Double = 0.0
    @Published public private(set) var elapsedSeconds: Double = 0.0

    func update(level: Double, elapsedSeconds nextElapsed: Double) {
        let clampedLevel = level.isFinite ? min(1.0, max(0.0, level)) : 0.0
        if abs(clampedLevel - inputLevel) >= 0.015 || (clampedLevel == 0 && inputLevel != 0) {
            inputLevel = clampedLevel
        }
        let clampedElapsed = nextElapsed.isFinite ? max(0.0, nextElapsed) : 0.0
        if clampedElapsed >= elapsedSeconds {
            elapsedSeconds = clampedElapsed
        }
    }

    func reset() {
        if inputLevel != 0.0 { inputLevel = 0.0 }
        if elapsedSeconds != 0.0 { elapsedSeconds = 0.0 }
    }
}

@MainActor
public final class LocalAudioRecorder: ObservableObject {
    public nonisolated static let defaultMinValidDurationSec: TimeInterval = 0.6
    private nonisolated static let tapPublishIntervalNs: UInt64 = 50_000_000

    @Published public private(set) var state: LocalAudioRecorderState = .idle
    public let meterState = LocalAudioRecorderMeterState()

    public var onRecordingFinished: ((URL, Double, LocalAudioRecordingMetrics) -> Void)?
    public var onRecordingTooShort: ((Double, LocalAudioRecordingMetrics) -> Void)?
    public var onTelemetryEvent: ((LocalAudioRecordingTelemetryEvent) -> Void)?

    public let minValidDurationSec: TimeInterval
    public var isRecording: Bool { state == .recording }
    public var isActive: Bool { state.isActive }

    private struct ActiveRunContext: Sendable {
        let runId: String
        let generation: UInt64
        let tempFileURL: URL
        let sampleRate: Double
        let channelCount: Int
        let startMs: Double
        let recordingStartUptimeNs: UInt64
    }

    private struct PendingStartContext: Sendable {
        let runId: String
        let generation: UInt64
        let tempFileURL: URL
        let requestedAtUptimeNs: UInt64
    }

    private let cleanupBox = RecorderSessionCleanupBox()
    private let tapThrottle = AudioRecorderTapThrottleGate()
    private let autoCancelOnLifecycleLoss: Bool
    private let authorizationStatusProvider: @Sendable () -> AVAuthorizationStatus
    private let engineSessionFactory: @Sendable () -> any LocalAudioEngineSession

    private var activeRun: ActiveRunContext?
    private var pendingStart: PendingStartContext?
    private var runGeneration: UInt64 = 0
    private var permissionGeneration: UInt64 = 0
    private var permissionTask: Task<Void, Never>?

    public convenience init(
        minValidDurationSec: TimeInterval = LocalAudioRecorder.defaultMinValidDurationSec,
        autoCancelOnLifecycleLoss: Bool = true
    ) {
        self.init(
            minValidDurationSec: minValidDurationSec,
            autoCancelOnLifecycleLoss: autoCancelOnLifecycleLoss,
            authorizationStatusProvider: { AVCaptureDevice.authorizationStatus(for: .audio) },
            engineSessionFactory: { LiveAudioEngineSession() }
        )
    }

#if DEBUG
    public convenience init(
        minValidDurationSec: TimeInterval = LocalAudioRecorder.defaultMinValidDurationSec,
        autoCancelOnLifecycleLoss: Bool = false,
        authorizationStatusProviderForTesting: @escaping @Sendable () -> AVAuthorizationStatus,
        engineSessionFactoryForTesting: @escaping @Sendable () -> any LocalAudioEngineSession
    ) {
        self.init(
            minValidDurationSec: minValidDurationSec,
            autoCancelOnLifecycleLoss: autoCancelOnLifecycleLoss,
            authorizationStatusProvider: authorizationStatusProviderForTesting,
            engineSessionFactory: engineSessionFactoryForTesting
        )
    }
#endif

    private init(
        minValidDurationSec: TimeInterval,
        autoCancelOnLifecycleLoss: Bool,
        authorizationStatusProvider: @escaping @Sendable () -> AVAuthorizationStatus,
        engineSessionFactory: @escaping @Sendable () -> any LocalAudioEngineSession
    ) {
        let clampedMin = minValidDurationSec.isFinite
            ? max(0.1, min(10.0, minValidDurationSec))
            : Self.defaultMinValidDurationSec
        self.minValidDurationSec = clampedMin
        self.autoCancelOnLifecycleLoss = autoCancelOnLifecycleLoss
        self.authorizationStatusProvider = authorizationStatusProvider
        self.engineSessionFactory = engineSessionFactory
        if autoCancelOnLifecycleLoss {
            registerLifecycleObservers()
        }
        _ = refreshAvailability()
    }

    deinit {
        permissionTask?.cancel()
        let box = cleanupBox
        box.setLatestGeneration(UInt64.max)
        box.engineQueue.async {
            _ = box.stopAndCloseWriterOnEngineQueue(deleteTempFile: true)
        }
        dsRunOnMain {
            box.unregisterLifecycleOnMain()
        }
    }

    @discardableResult
    public func refreshAvailability() -> LocalAudioRecorderState {
        guard !state.isActive && state != .requestingPermission && pendingStart == nil else { return state }
        switch authorizationStatusProvider() {
        case .authorized:
            state = .ready
        case .notDetermined:
            state = .idle
        case .denied, .restricted:
            state = .microphonePermissionDenied
        @unknown default:
            state = .microphonePermissionDenied
        }
        return state
    }

    public func startRecording(autoStartAfterPermission: Bool) {
        guard state != .recording && state != .requestingPermission && pendingStart == nil else { return }

        let runId = UUID().uuidString.lowercased()
        let micStatus = authorizationStatusProvider()
        switch micStatus {
        case .denied, .restricted:
            handleMicrophoneDenied(runId: runId, reason: "status_\(micStatus.rawValue)")
            return
        case .notDetermined:
            launchPermissionFlow(autoStartAfterPermission: autoStartAfterPermission)
            return
        case .authorized:
            break
        @unknown default:
            handleMicrophoneDenied(runId: runId, reason: "status_unknown")
            return
        }

        beginRecordingSession(runId: runId)
    }

    public func finishRecording() {
        guard state == .recording, let run = activeRun else { return }
        let stopRequestedNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let wallDurationSec = Self.elapsedMs(since: run.recordingStartUptimeNs, nowNs: stopRequestedNs) / 1000.0
        let minDurationSec = minValidDurationSec

        resetActiveRunState()
        let stopGeneration = runGeneration
        state = .ready

        let box = cleanupBox
        box.engineQueue.async { [weak self] in
            let stopMeasured = ObsSignposter.audioRecorder.measure("stop") { () -> (LocalAudioFileCloseSummary?, Int64, Bool) in
                let summary = box.stopAndCloseWriterOnEngineQueue(deleteTempFile: false)
                if summary?.writeErrorDomain != nil {
                    try? FileManager.default.removeItem(at: run.tempFileURL)
                    return (summary, 0, true)
                }

                let frameDurationSec = summary?.audioDurationSec ?? 0
                let resolvedDurationSec = frameDurationSec > 0 ? frameDurationSec : wallDurationSec
                let fileBytes = Self.fileByteSize(at: run.tempFileURL)
                let isTooShort = resolvedDurationSec < minDurationSec
                let isEmptyFile = fileBytes <= 0 || (summary?.writtenFrames ?? 0) <= 0
                if isTooShort || isEmptyFile {
                    try? FileManager.default.removeItem(at: run.tempFileURL)
                    return (summary, fileBytes, true)
                }
                return (summary, fileBytes, false)
            }

            let summary = stopMeasured.result.0
            let fileBytes = stopMeasured.result.1
            let didDeleteTempFile = stopMeasured.result.2
            let stopMs = stopMeasured.elapsedMs

            Task { @MainActor [weak self] in
                guard let self, self.runGeneration == stopGeneration else {
                    if !didDeleteTempFile {
                        box.engineQueue.async {
                            try? FileManager.default.removeItem(at: run.tempFileURL)
                        }
                    }
                    return
                }
                self.completeFinishRecording(
                    run: run,
                    summary: summary,
                    wallDurationSec: wallDurationSec,
                    stopMs: stopMs,
                    fileBytes: fileBytes
                )
            }
        }
    }

    private func completeFinishRecording(
        run: ActiveRunContext,
        summary: LocalAudioFileCloseSummary?,
        wallDurationSec: Double,
        stopMs: Double,
        fileBytes: Int64
    ) {
        let encodedSampleRate = summary?.encodedSampleRate ?? run.sampleRate
        let encodedChannels = summary?.encodedChannelCount ?? run.channelCount

        if let errDomain = summary?.writeErrorDomain,
           let errCode = summary?.writeErrorCode,
           let errMsg = summary?.writeErrorMessage {
            failCurrentRun(
                metrics: LocalAudioRecordingMetrics(
                    runId: run.runId, startMs: run.startMs, stopMs: stopMs, audioDurationMs: wallDurationSec * 1000.0,
                    sampleRate: encodedSampleRate, channelCount: encodedChannels,
                    errorDomain: errDomain, errorCode: errCode, errorMessage: errMsg
                ),
                userMessage: "本地录音写入失败：\(errMsg)"
            )
            return
        }

        let frameDurationSec = summary?.audioDurationSec ?? 0
        let resolvedDurationSec = frameDurationSec > 0 ? frameDurationSec : wallDurationSec
        let audioDurationMs = resolvedDurationSec * 1000.0

        let isTooShort = resolvedDurationSec < minValidDurationSec
        let isEmptyFile = fileBytes <= 0 || (summary?.writtenFrames ?? 0) <= 0
        let metrics = LocalAudioRecordingMetrics(
            runId: run.runId, startMs: run.startMs, stopMs: stopMs, audioDurationMs: audioDurationMs,
            fileBytes: fileBytes, sampleRate: encodedSampleRate, channelCount: encodedChannels
        )
        if isTooShort || isEmptyFile {
            let reason = isTooShort ? "duration_below_minimum" : "empty_audio_file"
            state = .ready
            ObsLog.audioRecorder.info(
                "Local audio recording too short (run=\(run.runId, privacy: .public), reason=\(reason, privacy: .public), audio_ms=\(String(format: "%.1f", audioDurationMs), privacy: .public), bytes=\(fileBytes, privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(stage: .tooShort, reason: reason, metrics: metrics))
            onRecordingTooShort?(resolvedDurationSec, metrics)
            return
        }

        state = .ready
        ObsLog.audioRecorder.info(
            "Local audio recorded (run=\(run.runId, privacy: .public), audio_ms=\(String(format: "%.1f", audioDurationMs), privacy: .public), stop_ms=\(String(format: "%.1f", stopMs), privacy: .public), bytes=\(fileBytes, privacy: .public), rate=\(Int(encodedSampleRate.rounded()), privacy: .public), ch=\(encodedChannels, privacy: .public))"
        )
        emitTelemetry(LocalAudioRecordingTelemetryEvent(stage: .recorded, metrics: metrics))
        onRecordingFinished?(run.tempFileURL, resolvedDurationSec, metrics)
    }

    public func cancelRecording(reason: String) {
        let sanitizedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "user_cancelled"
            : reason

        if state == .requestingPermission {
            permissionGeneration &+= 1
            permissionTask?.cancel()
            permissionTask = nil
            let runId = UUID().uuidString.lowercased()
            state = .idle
            _ = refreshAvailability()
            ObsLog.audioRecorder.info("Microphone permission flow cancelled (reason=\(sanitizedReason, privacy: .public))")
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: runId,
                stage: .cancelled,
                reason: sanitizedReason
            ))
            return
        }

        let priorRun = activeRun
        let priorPending = pendingStart
        let wasActive = state.isActive || priorRun != nil || priorPending != nil
        let writtenSecSnapshot = cleanupBox.currentWriterDurationSecSnapshot()
        let fallbackTempURL = priorRun?.tempFileURL ?? priorPending?.tempFileURL

        resetActiveRunState()
        let box = cleanupBox
        box.engineQueue.async {
            _ = box.stopAndCloseWriterOnEngineQueue(
                deleteTempFile: true,
                fallbackTempFileURL: fallbackTempURL
            )
        }

        guard wasActive else { return }

        if let priorRun {
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let wallMs = Self.elapsedMs(since: priorRun.recordingStartUptimeNs, nowNs: nowNs)
            let audioMs = writtenSecSnapshot > 0 ? (writtenSecSnapshot * 1000.0) : wallMs
            ObsLog.audioRecorder.info(
                "Local audio recording cancelled (run=\(priorRun.runId, privacy: .public), reason=\(sanitizedReason, privacy: .public), audio_ms=\(String(format: "%.1f", audioMs), privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: priorRun.runId,
                stage: .cancelled,
                reason: sanitizedReason,
                startMs: priorRun.startMs,
                audioDurationMs: audioMs,
                sampleRate: priorRun.sampleRate,
                channelCount: priorRun.channelCount
            ))
        } else if let priorPending {
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let wallMs = Self.elapsedMs(since: priorPending.requestedAtUptimeNs, nowNs: nowNs)
            ObsLog.audioRecorder.info(
                "Local audio recording cancelled during startup (run=\(priorPending.runId, privacy: .public), reason=\(sanitizedReason, privacy: .public), audio_ms=\(String(format: "%.1f", wallMs), privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: priorPending.runId,
                stage: .cancelled,
                reason: sanitizedReason,
                audioDurationMs: wallMs
            ))
        }
        state = .ready
    }

    public func discardTempFile(_ url: URL) {
        guard url.isFileURL else { return }
        let box = cleanupBox
        box.engineQueue.async {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    public func openMicrophonePrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

#if DEBUG
    public func activateSimulatedRecordingForTesting(
        runId: String,
        tempFileURL: URL,
        sampleRate: Double = 48_000,
        channelCount: Int = 1
    ) {
        runGeneration &+= 1
        let gen = runGeneration
        cleanupBox.setLatestGeneration(gen)
        let box = cleanupBox
        box.engineQueue.async {
            box.activeTempFileURL = tempFileURL
        }
        pendingStart = nil
        activeRun = ActiveRunContext(
            runId: runId,
            generation: gen,
            tempFileURL: tempFileURL,
            sampleRate: sampleRate,
            channelCount: channelCount,
            startMs: 12.5,
            recordingStartUptimeNs: RuntimePerfSampler.monotonicUptimeNanoseconds()
        )
        state = .recording
    }

    public func waitForEngineQueueIdleForTesting() async {
        let queue = cleanupBox.engineQueue
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }
#endif

    private func registerLifecycleObservers() {
        guard cleanupBox.lifecycleToken == nil else { return }
        cleanupBox.lifecycleToken = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                guard let self, self.state.isActive || self.pendingStart != nil else { return }
                self.cancelRecording(reason: "app_resign_active")
            },
            onBecomeActive: { [weak self] in
                guard let self, !self.state.isActive, self.state != .requestingPermission, self.pendingStart == nil else { return }
                _ = self.refreshAvailability()
            },
            onVisibilityChanged: { [weak self] isVisible in
                guard let self, !isVisible, self.state.isActive || self.pendingStart != nil else { return }
                self.cancelRecording(reason: "window_hidden")
            },
            onTerminate: { [weak self] in
                self?.cancelRecording(reason: "app_terminate")
            }
        )
    }

    private func launchPermissionFlow(autoStartAfterPermission: Bool) {
        permissionTask?.cancel()
        state = .requestingPermission
        permissionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.performPermissionRequest()
            guard !Task.isCancelled else { return }
            self.permissionTask = nil
            if granted && autoStartAfterPermission {
                self.startRecording(autoStartAfterPermission: false)
            }
        }
    }

    private func performPermissionRequest() async -> Bool {
        let runId = UUID().uuidString.lowercased()
        permissionGeneration &+= 1
        let expectedPermGen = permissionGeneration
        state = .requestingPermission

        let status = authorizationStatusProvider()
        switch status {
        case .authorized:
            state = .ready
            return true
        case .denied, .restricted:
            handleMicrophoneDenied(runId: runId, reason: "status_\(status.rawValue)")
            return false
        case .notDetermined:
            ObsLog.audioRecorder.info("Requesting microphone authorization (run=\(runId, privacy: .public))")
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: runId,
                stage: .authRequest,
                reason: "microphone"
            ))
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled, permissionGeneration == expectedPermGen else { return false }
            if !granted {
                handleMicrophoneDenied(runId: runId, reason: "prompt_denied")
                return false
            }
            state = .ready
            ObsLog.audioRecorder.info("Microphone authorization granted (run=\(runId, privacy: .public))")
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: runId,
                stage: .authRequest,
                reason: "microphone_granted"
            ))
            return true
        @unknown default:
            handleMicrophoneDenied(runId: runId, reason: "status_unknown")
            return false
        }
    }

    private func handleMicrophoneDenied(runId: String, reason: String) {
        state = .microphonePermissionDenied
        ObsLog.audioRecorder.warning(
            "Microphone authorization denied (run=\(runId, privacy: .public), reason=\(reason, privacy: .public))"
        )
        emitTelemetry(LocalAudioRecordingTelemetryEvent(
            runId: runId,
            stage: .micDenied,
            reason: reason
        ))
    }

    private func beginRecordingSession(runId: String) {
        tapThrottle.reset()
        runGeneration &+= 1
        let gen = runGeneration
        cleanupBox.setLatestGeneration(gen)
        activeRun = nil
        meterState.reset()

        let tempFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-spoken-\(runId).m4a")
        let sessionStartUptimeNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        pendingStart = PendingStartContext(
            runId: runId,
            generation: gen,
            tempFileURL: tempFileURL,
            requestedAtUptimeNs: sessionStartUptimeNs
        )

        let box = cleanupBox
        let throttle = tapThrottle
        let sessionFactory = engineSessionFactory

        box.engineQueue.async { [weak self] in
            guard box.isCurrentGeneration(gen) else { return }

            _ = box.stopAndCloseWriterOnEngineQueue(deleteTempFile: true)
            try? FileManager.default.removeItem(at: tempFileURL)

            guard box.isCurrentGeneration(gen) else { return }

            do {
                let measured = try ObsSignposter.audioRecorder.measure("start") { () throws -> (sampleRate: Double, channelCount: Int) in
                    let session = sessionFactory()
                    let inputFormat = session.inputFormat
                    guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                        throw LocalAudioRecorderError.noAudioInput
                    }

                    let writer = try LocalAudioFileWriter(
                        outputURL: tempFileURL,
                        inputFormat: inputFormat,
                        onWriteError: { [weak self] domain, code, message in
                            Task { @MainActor [weak self] in
                                self?.handleTapWriteError(
                                    generation: gen,
                                    domain: domain,
                                    code: code,
                                    message: message
                                )
                            }
                        }
                    )
                    box.engineSession = session
                    box.activeSessionGeneration = gen
                    box.writer = writer
                    box.setActiveWriterSnapshot(writer)
                    box.activeTempFileURL = tempFileURL

                    session.installTap(bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                        let writeResult = writer.append(buffer)
                        if let err = writeResult.newError {
                            Task { @MainActor [weak self] in
                                self?.handleTapWriteError(
                                    generation: gen,
                                    domain: err.domain,
                                    code: err.code,
                                    message: err.message
                                )
                            }
                            return
                        }

                        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                        guard throttle.shouldEmit(nowNs: nowNs, minIntervalNs: Self.tapPublishIntervalNs) else { return }
                        let level = Self.normalizedRMSLevel(from: buffer)
                        let wallSec = Self.elapsedMs(since: sessionStartUptimeNs, nowNs: nowNs) / 1000.0
                        let elapsed = max(writeResult.durationSec, wallSec)
                        Task { @MainActor [weak self] in
                            self?.applyTapMetrics(level: level, elapsedSeconds: elapsed, generation: gen)
                        }
                    }
                    box.hasInstalledTap = true

                    session.prepare()
                    try session.start()
                    box.configChangeObserver = session.observeConfigurationChange { [weak self] in
                        guard let self, self.runGeneration == gen, self.state == .recording else { return }
                        self.cancelRecording(reason: "audio_configuration_changed")
                    }
                    return (writer.outputSampleRate, writer.outputChannelCount)
                }

                guard box.isCurrentGeneration(gen) else {
                    _ = box.stopAndCloseWriterOnEngineQueue(deleteTempFile: true, fallbackTempFileURL: tempFileURL)
                    return
                }

                let recordingStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                box.recordingSignpostHandle = ObsSignposter.beginAudioRecorderInterval("recording")
                let startMs = measured.elapsedMs
                let sampleRate = measured.result.sampleRate
                let channelCount = measured.result.channelCount

                Task { @MainActor [weak self] in
                    guard let self, self.runGeneration == gen else {
                        box.engineQueue.async {
                            _ = box.stopAndCloseWriterOnEngineQueue(
                                deleteTempFile: true,
                                fallbackTempFileURL: tempFileURL,
                                onlyIfGenerationMatches: gen
                            )
                        }
                        return
                    }
                    self.pendingStart = nil
                    self.activeRun = ActiveRunContext(
                        runId: runId,
                        generation: gen,
                        tempFileURL: tempFileURL,
                        sampleRate: sampleRate,
                        channelCount: channelCount,
                        startMs: startMs,
                        recordingStartUptimeNs: recordingStartNs
                    )
                    self.state = .recording

                    ObsLog.audioRecorder.info(
                        "Local audio recording started (run=\(runId, privacy: .public), start_ms=\(String(format: "%.1f", startMs), privacy: .public), rate=\(Int(sampleRate.rounded()), privacy: .public), ch=\(channelCount, privacy: .public))"
                    )
                    self.emitTelemetry(LocalAudioRecordingTelemetryEvent(
                        runId: runId,
                        stage: .recordingStart,
                        startMs: startMs,
                        sampleRate: sampleRate,
                        channelCount: channelCount
                    ))
                }
            } catch {
                _ = box.stopAndCloseWriterOnEngineQueue(deleteTempFile: true, fallbackTempFileURL: tempFileURL)

                let domain: String
                let code: Int
                let userMessage: String
                let rawErrorDescription = error.localizedDescription
                if let localErr = error as? LocalAudioRecorderError {
                    domain = localErr.domain
                    code = localErr.code
                    userMessage = localErr.localizedDescription
                } else {
                    let nsErr = error as NSError
                    domain = nsErr.domain
                    code = nsErr.code
                    userMessage = "无法启动本地麦克风录音：\(ObsSanitizer.sanitizeText(nsErr.localizedDescription, maxLength: 160))"
                }

                Task { @MainActor [weak self] in
                    guard let self, self.runGeneration == gen else { return }
                    self.failCurrentRun(
                        metrics: LocalAudioRecordingMetrics(
                            runId: runId,
                            errorDomain: domain,
                            errorCode: code,
                            errorMessage: rawErrorDescription
                        ),
                        userMessage: userMessage
                    )
                }
            }
        }
    }

    private func applyTapMetrics(level: Double, elapsedSeconds nextElapsed: Double, generation: UInt64) {
        guard runGeneration == generation, state == .recording else { return }
        meterState.update(level: level, elapsedSeconds: nextElapsed)
    }

    private func handleTapWriteError(generation: UInt64, domain: String, code: Int, message: String) {
        guard runGeneration == generation, let run = activeRun, state == .recording else { return }
        failCurrentRun(
            metrics: LocalAudioRecordingMetrics(
                runId: run.runId, startMs: run.startMs, audioDurationMs: Self.elapsedMs(since: run.recordingStartUptimeNs),
                sampleRate: run.sampleRate, channelCount: run.channelCount,
                errorDomain: domain, errorCode: code, errorMessage: message
            ),
            userMessage: "本地录音写入中断：\(message)"
        )
    }

    private func resetActiveRunState() {
        runGeneration &+= 1
        cleanupBox.setLatestGeneration(runGeneration)
        pendingStart = nil
        activeRun = nil
        meterState.reset()
        tapThrottle.reset()
    }

    private func failCurrentRun(metrics: LocalAudioRecordingMetrics, userMessage: String) {
        let fallbackTempURL = activeRun?.tempFileURL ?? pendingStart?.tempFileURL
        resetActiveRunState()
        let box = cleanupBox
        box.engineQueue.async {
            _ = box.stopAndCloseWriterOnEngineQueue(
                deleteTempFile: true,
                fallbackTempFileURL: fallbackTempURL
            )
        }
        state = .error(ObsSanitizer.sanitizeText(userMessage, maxLength: 256))
        ObsLog.audioRecorder.error(
            "Local audio recorder error (run=\(metrics.runId, privacy: .public), domain=\(metrics.errorDomain ?? "", privacy: .public), code=\(metrics.errorCode ?? 0, privacy: .public)): \(metrics.errorMessage ?? "", privacy: .public)"
        )
        emitTelemetry(LocalAudioRecordingTelemetryEvent(stage: .error, metrics: metrics))
    }

    private func emitTelemetry(_ event: LocalAudioRecordingTelemetryEvent) {
        onTelemetryEvent?(event)
    }

    private nonisolated static func elapsedMs(
        since startUptimeNs: UInt64,
        nowNs: UInt64 = RuntimePerfSampler.monotonicUptimeNanoseconds()
    ) -> Double {
        guard nowNs >= startUptimeNs else { return 0 }
        return Double(nowNs - startUptimeNs) / 1_000_000.0
    }

    private nonisolated static func fileByteSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return max(0, number.int64Value)
    }

    public nonisolated static func normalizedRMSLevel(from buffer: AVAudioPCMBuffer) -> Double {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0.0 }
        let stride = buffer.format.isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
        var sumSquares = 0.0

        if let channelData = buffer.floatChannelData {
            let samples = channelData[0]
            for idx in 0..<frameLength {
                let sample = Double(samples[idx * stride])
                sumSquares += sample * sample
            }
        } else if let channelData = buffer.int16ChannelData {
            let samples = channelData[0]
            let inv = 1.0 / 32768.0
            for idx in 0..<frameLength {
                let sample = Double(samples[idx * stride]) * inv
                sumSquares += sample * sample
            }
        } else if let channelData = buffer.int32ChannelData {
            let samples = channelData[0]
            let inv = 1.0 / 2147483648.0
            for idx in 0..<frameLength {
                let sample = Double(samples[idx * stride]) * inv
                sumSquares += sample * sample
            }
        } else {
            return 0.0
        }

        let rms = sqrt(sumSquares / Double(frameLength))
        guard rms.isFinite && rms > 1e-7 else { return 0.0 }
        let db = 20.0 * log10(rms)
        let normalized = (db + 50.0) / 42.0
        return min(1.0, max(0.0, normalized))
    }
}
