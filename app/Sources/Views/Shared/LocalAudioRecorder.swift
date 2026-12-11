import AVFoundation
import AppKit
import Combine
import Foundation
import IELTSData
import os

public enum LocalAudioRecorderState: Equatable, Hashable, Sendable {
    case idle
    case requestingPermission
    case ready
    case recording
    case microphonePermissionDenied
    case error(String)

    public var isRecording: Bool { self == .recording }
    public var isActive: Bool { self == .recording }
    public var isPermissionDenied: Bool { self == .microphonePermissionDenied }
    public var canStartRecording: Bool {
        switch self {
        case .idle, .ready, .error:
            return true
        case .requestingPermission, .recording, .microphonePermissionDenied:
            return false
        }
    }
}

public enum LocalAudioRecordingTelemetryStage: String, Codable, CaseIterable, Hashable, Sendable {
    case authRequest = "auth_request"
    case micDenied = "mic_denied"
    case recordingStart = "recording_start"
    case recorded = "recorded"
    case tooShort = "too_short"
    case cancelled = "cancelled"
    case error = "error"
}

public struct LocalAudioRecordingMetrics: Codable, Equatable, Hashable, Sendable {
    public let runId: String
    public let startMs: Double?
    public let stopMs: Double?
    public let audioDurationMs: Double?
    public let fileBytes: Int64?
    public let sampleRate: Double?
    public let channelCount: Int?
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        runId: String,
        startMs: Double? = nil,
        stopMs: Double? = nil,
        audioDurationMs: Double? = nil,
        fileBytes: Int64? = nil,
        sampleRate: Double? = nil,
        channelCount: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.runId = runId
        self.startMs = startMs
        self.stopMs = stopMs
        self.audioDurationMs = audioDurationMs
        self.fileBytes = fileBytes
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = extra
        meta["run_id"] = runId
        if let startMs, startMs.isFinite {
            meta["start_ms"] = String(format: "%.1f", max(0, startMs))
        }
        if let stopMs, stopMs.isFinite {
            meta["stop_ms"] = String(format: "%.1f", max(0, stopMs))
        }
        if let audioDurationMs, audioDurationMs.isFinite {
            meta["audio_duration_ms"] = String(format: "%.1f", max(0, audioDurationMs))
        }
        if let fileBytes {
            meta["file_bytes"] = "\(max(0, fileBytes))"
        }
        if let sampleRate, sampleRate.isFinite {
            meta["sample_rate"] = String(format: "%.0f", max(0, sampleRate))
        }
        if let channelCount {
            meta["channel_count"] = "\(max(0, channelCount))"
        }
        if let errorDomain, !errorDomain.isEmpty {
            meta["error_domain"] = errorDomain
        }
        if let errorCode {
            meta["error_code"] = "\(errorCode)"
        }
        if let errorMessage, !errorMessage.isEmpty {
            meta["error_message"] = errorMessage
        }
        return meta
    }
}

public struct LocalAudioRecordingTelemetryEvent: Codable, Equatable, Hashable, Sendable {
    public let timestamp: String
    public let runId: String
    public let stage: LocalAudioRecordingTelemetryStage
    public let reason: String?
    public let startMs: Double?
    public let stopMs: Double?
    public let audioDurationMs: Double?
    public let fileBytes: Int64?
    public let sampleRate: Double?
    public let channelCount: Int?
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        timestamp: String = ObsTimestamp.nowISO8601(),
        runId: String,
        stage: LocalAudioRecordingTelemetryStage,
        reason: String? = nil,
        startMs: Double? = nil,
        stopMs: Double? = nil,
        audioDurationMs: Double? = nil,
        fileBytes: Int64? = nil,
        sampleRate: Double? = nil,
        channelCount: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.timestamp = timestamp
        self.runId = runId
        self.stage = stage
        self.reason = reason
        self.startMs = startMs
        self.stopMs = stopMs
        self.audioDurationMs = audioDurationMs
        self.fileBytes = fileBytes
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public var isError: Bool {
        switch stage {
        case .micDenied, .error:
            return true
        case .authRequest, .recordingStart, .recorded, .tooShort, .cancelled:
            return false
        }
    }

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
            runId: runId,
            startMs: startMs,
            stopMs: stopMs,
            audioDurationMs: audioDurationMs,
            fileBytes: fileBytes,
            sampleRate: sampleRate,
            channelCount: channelCount,
            errorDomain: errorDomain,
            errorCode: errorCode,
            errorMessage: errorMessage
        )
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = metrics.toObservabilityMeta(extra: extra)
        meta["stage"] = stage.rawValue
        meta["outcome"] = stage.rawValue
        if let reason, !reason.isEmpty {
            meta["reason"] = reason
        }
        return meta
    }
}

private enum LocalAudioRecorderError: LocalizedError {
    case noAudioInput
    case converterCreationFailed
    case bufferAllocationFailed

    var domain: String { "LocalAudioRecorder" }

    var code: Int {
        switch self {
        case .noAudioInput: return -1
        case .converterCreationFailed: return -2
        case .bufferAllocationFailed: return -3
        }
    }

    var errorDescription: String? {
        switch self {
        case .noAudioInput:
            return "未检测到可用的麦克风输入设备，请检查系统音频输入设置。"
        case .converterCreationFailed:
            return "无法初始化本地音频编码格式转换器，请检查系统麦克风采样率设置。"
        case .bufferAllocationFailed:
            return "无法分配本地音频录制缓冲区。"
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

internal struct LocalAudioFileCloseSummary: Sendable {
    let writtenFrames: AVAudioFramePosition
    let encodedSampleRate: Double
    let encodedChannelCount: Int
    let writeErrorDomain: String?
    let writeErrorCode: Int?
    let writeErrorMessage: String?

    var audioDurationSec: Double {
        guard writtenFrames > 0 && encodedSampleRate > 0 else { return 0 }
        return Double(writtenFrames) / encodedSampleRate
    }
}

/// Thread-safe `.m4a` (MPEG-4 AAC) writer accepting arbitrary macOS hardware `AVAudioFormat`
/// tap buffers (1ch/2ch/multi-channel, 8kHz..96kHz, Float32/Int16, interleaved/non-interleaved).
internal final class LocalAudioFileWriter: @unchecked Sendable {
    let outputURL: URL
    let outputSampleRate: Double
    let outputChannelCount: Int

    private struct MutableState {
        var audioFile: AVAudioFile?
        var converter: AVAudioConverter?
        var converterInputFormat: AVAudioFormat?
        var extractMonoFromMultiChannel: Bool
        var writtenFrames: AVAudioFramePosition = 0
        var isClosed = false
        var firstWriteError: (domain: String, code: Int, message: String)?
    }

    private let stateLock: OSAllocatedUnfairLock<MutableState>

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

    init(outputURL: URL, inputFormat: AVAudioFormat) throws {
        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            throw LocalAudioRecorderError.noAudioInput
        }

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
            effectiveInputFormat = monoFmt
        } else {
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

        self.outputURL = outputURL
        self.outputSampleRate = processingFormat.sampleRate
        self.outputChannelCount = Int(processingFormat.channelCount)
        self.stateLock = OSAllocatedUnfairLock(
            initialState: MutableState(
                audioFile: audioFile,
                converter: converter,
                converterInputFormat: converter != nil ? effectiveInputFormat : nil,
                extractMonoFromMultiChannel: extractMono
            )
        )
    }

    /// Writes a PCM buffer and returns `(audioDurationSec, firstWriteErrorIfJustOccurred)`.
    func append(_ buffer: AVAudioPCMBuffer) -> (durationSec: Double, newError: (domain: String, code: Int, message: String)?) {
        let rate = outputSampleRate
        return stateLock.withLock { state in
            guard !state.isClosed, state.firstWriteError == nil, let file = state.audioFile else {
                let dur = rate > 0 ? Double(state.writtenFrames) / rate : 0
                return (dur, nil)
            }
            guard buffer.frameLength > 0 else {
                let dur = rate > 0 ? Double(state.writtenFrames) / rate : 0
                return (dur, nil)
            }

            do {
                let preparedBuffer: AVAudioPCMBuffer
                if state.extractMonoFromMultiChannel {
                    preparedBuffer = try Self.extractFirstChannelMonoFloat32(from: buffer)
                } else {
                    preparedBuffer = buffer
                }

                let writableBuffer: AVAudioPCMBuffer
                if let converter = state.converter {
                    writableBuffer = try Self.convertBuffer(preparedBuffer, using: converter, to: file.processingFormat)
                } else {
                    writableBuffer = preparedBuffer
                }

                if writableBuffer.frameLength > 0 {
                    try file.write(from: writableBuffer)
                    state.writtenFrames += AVAudioFramePosition(writableBuffer.frameLength)
                }
                let dur = rate > 0 ? Double(state.writtenFrames) / rate : 0
                return (dur, nil)
            } catch {
                let nsErr = error as NSError
                let sanitized = ObsSanitizer.sanitizeText(nsErr.localizedDescription, maxLength: 256)
                let info = (nsErr.domain, nsErr.code, sanitized)
                state.firstWriteError = info
                let dur = rate > 0 ? Double(state.writtenFrames) / rate : 0
                return (dur, info)
            }
        }
    }

    /// Synchronously flushes and closes the underlying `AVAudioFile` (`moov` atom written to disk).
    func close() -> LocalAudioFileCloseSummary {
        let rate = outputSampleRate
        let channels = outputChannelCount
        return stateLock.withLock { state in
            state.isClosed = true
            state.converter = nil
            state.converterInputFormat = nil
            // Releasing the last reference to AVAudioFile flushes AAC packets and finalizes the .m4a container.
            state.audioFile = nil
            return LocalAudioFileCloseSummary(
                writtenFrames: state.writtenFrames,
                encodedSampleRate: rate,
                encodedChannelCount: channels,
                writeErrorDomain: state.firstWriteError?.domain,
                writeErrorCode: state.firstWriteError?.code,
                writeErrorMessage: state.firstWriteError?.message
            )
        }
    }

    private static func extractFirstChannelMonoFloat32(from buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let frames = buffer.frameLength
        guard let monoFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: buffer.format.sampleRate,
            channels: 1,
            interleaved: false
        ), let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames),
              let dst = monoBuffer.floatChannelData?[0] else {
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
        to outputFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let ratio = outputFormat.sampleRate / max(1.0, input.format.sampleRate)
        let capacity = max(1, AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw LocalAudioRecorderError.bufferAllocationFailed
        }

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

private final class RecorderSessionCleanupBox: @unchecked Sendable {
    var audioEngine: AVAudioEngine?
    var hasInstalledTap = false
    var writer: LocalAudioFileWriter?
    var activeTempFileURL: URL?
    var configChangeObserver: NSObjectProtocol?
    var lifecycleToken: UInt64?
    var recordingSignpostHandle: ObsSignpostHandle?

    func stopAudioCaptureOnMain() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let engine = audioEngine {
            if hasInstalledTap {
                engine.inputNode.removeTap(onBus: 0)
                hasInstalledTap = false
            }
            if engine.isRunning {
                engine.stop()
            }
        }
        audioEngine = nil
    }

    func endRecordingIntervalOnMain() {
        guard let handle = recordingSignpostHandle else { return }
        recordingSignpostHandle = nil
        _ = handle.end()
    }

    @discardableResult
    func stopAndCloseWriterOnMain(deleteTempFile: Bool) -> LocalAudioFileCloseSummary? {
        stopAudioCaptureOnMain()
        let summary = writer?.close()
        writer = nil
        endRecordingIntervalOnMain()
        if deleteTempFile, let url = activeTempFileURL {
            activeTempFileURL = nil
            try? FileManager.default.removeItem(at: url)
        } else if !deleteTempFile {
            activeTempFileURL = nil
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
public final class LocalAudioRecorder: ObservableObject {
    public nonisolated static let defaultMinValidDurationSec: TimeInterval = 0.6
    private nonisolated static let tapPublishIntervalNs: UInt64 = 50_000_000

    @Published public private(set) var state: LocalAudioRecorderState = .idle
    @Published public private(set) var inputLevel: Double = 0.0
    @Published public private(set) var elapsedSeconds: Double = 0.0

    public var onRecordingFinished: ((URL, Double, LocalAudioRecordingMetrics) -> Void)?
    public var onRecordingTooShort: ((Double, LocalAudioRecordingMetrics) -> Void)?
    public var onTelemetryEvent: ((LocalAudioRecordingTelemetryEvent) -> Void)?

    public let minValidDurationSec: TimeInterval
    public var isRecording: Bool { state == .recording }
    public var isActive: Bool { state.isActive }

    private struct ActiveRunContext {
        let runId: String
        let generation: UInt64
        let tempFileURL: URL
        let sampleRate: Double
        let channelCount: Int
        let startMs: Double
        let recordingStartUptimeNs: UInt64
    }

    private let cleanupBox = RecorderSessionCleanupBox()
    private let tapThrottle = AudioRecorderTapThrottleGate()
    private let autoCancelOnLifecycleLoss: Bool

    private var activeRun: ActiveRunContext?
    private var runGeneration: UInt64 = 0
    private var permissionGeneration: UInt64 = 0
    private var permissionTask: Task<Void, Never>?

    public init(
        minValidDurationSec: TimeInterval = LocalAudioRecorder.defaultMinValidDurationSec,
        autoCancelOnLifecycleLoss: Bool = true
    ) {
        let clampedMin = minValidDurationSec.isFinite
            ? max(0.1, min(10.0, minValidDurationSec))
            : Self.defaultMinValidDurationSec
        self.minValidDurationSec = clampedMin
        self.autoCancelOnLifecycleLoss = autoCancelOnLifecycleLoss
        if autoCancelOnLifecycleLoss {
            registerLifecycleObservers()
        }
        _ = refreshAvailability()
    }

    deinit {
        permissionTask?.cancel()
        let box = cleanupBox
        dsRunOnMain {
            _ = box.stopAndCloseWriterOnMain(deleteTempFile: true)
            box.unregisterLifecycleOnMain()
        }
    }

    @discardableResult
    public func refreshAvailability() -> LocalAudioRecorderState {
        guard !state.isActive && state != .requestingPermission else { return state }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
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

    @discardableResult
    public func requestPermissions() async -> Bool {
        if state.isActive { return true }
        guard state != .requestingPermission else { return false }
        return await performPermissionRequest()
    }

    public func startRecording() {
        startRecording(autoStartAfterPermission: false)
    }

    public func startRecording(autoStartAfterPermission: Bool) {
        guard state != .recording && state != .requestingPermission else { return }

        let runId = UUID().uuidString.lowercased()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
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

        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        elapsedSeconds = 0.0
        tapThrottle.reset()

        let stopMeasured = ObsSignposter.audioRecorder.measure("stop") { () -> (LocalAudioFileCloseSummary?, Double) in
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let wallDurationSec = Self.elapsedMs(since: run.recordingStartUptimeNs, nowNs: nowNs) / 1000.0
            let summary = cleanupBox.stopAndCloseWriterOnMain(deleteTempFile: false)
            return (summary, wallDurationSec)
        }

        let summary = stopMeasured.result.0
        let wallDurationSec = stopMeasured.result.1
        let stopMs = stopMeasured.elapsedMs
        let encodedSampleRate = summary?.encodedSampleRate ?? run.sampleRate
        let encodedChannels = summary?.encodedChannelCount ?? run.channelCount

        if let errDomain = summary?.writeErrorDomain,
           let errCode = summary?.writeErrorCode,
           let errMsg = summary?.writeErrorMessage {
            discardTempFile(run.tempFileURL)
            failCurrentRun(
                runId: run.runId,
                startMs: run.startMs,
                stopMs: stopMs,
                audioDurationMs: wallDurationSec * 1000.0,
                sampleRate: encodedSampleRate,
                channelCount: encodedChannels,
                domain: errDomain,
                code: errCode,
                message: errMsg,
                userMessage: "本地录音写入失败：\(errMsg)"
            )
            return
        }

        let frameDurationSec = summary?.audioDurationSec ?? 0
        let resolvedDurationSec = frameDurationSec > 0 ? frameDurationSec : wallDurationSec
        let audioDurationMs = resolvedDurationSec * 1000.0
        let fileBytes = Self.fileByteSize(at: run.tempFileURL)

        let isTooShort = resolvedDurationSec < minValidDurationSec
        let isEmptyFile = fileBytes <= 0 || (summary?.writtenFrames ?? 0) <= 0
        if isTooShort || isEmptyFile {
            let reason = isTooShort ? "duration_below_minimum" : "empty_audio_file"
            discardTempFile(run.tempFileURL)
            state = .ready

            let metrics = LocalAudioRecordingMetrics(
                runId: run.runId,
                startMs: run.startMs,
                stopMs: stopMs,
                audioDurationMs: audioDurationMs,
                fileBytes: fileBytes,
                sampleRate: encodedSampleRate,
                channelCount: encodedChannels
            )
            ObsLog.audioRecorder.info(
                "Local audio recording too short (run=\(run.runId, privacy: .public), reason=\(reason, privacy: .public), audio_ms=\(String(format: "%.1f", audioDurationMs), privacy: .public), bytes=\(fileBytes, privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: run.runId,
                stage: .tooShort,
                reason: reason,
                startMs: run.startMs,
                stopMs: stopMs,
                audioDurationMs: audioDurationMs,
                fileBytes: fileBytes,
                sampleRate: encodedSampleRate,
                channelCount: encodedChannels
            ))
            onRecordingTooShort?(resolvedDurationSec, metrics)
            return
        }

        state = .ready
        let metrics = LocalAudioRecordingMetrics(
            runId: run.runId,
            startMs: run.startMs,
            stopMs: stopMs,
            audioDurationMs: audioDurationMs,
            fileBytes: fileBytes,
            sampleRate: encodedSampleRate,
            channelCount: encodedChannels
        )
        ObsLog.audioRecorder.info(
            "Local audio recorded (run=\(run.runId, privacy: .public), audio_ms=\(String(format: "%.1f", audioDurationMs), privacy: .public), stop_ms=\(String(format: "%.1f", stopMs), privacy: .public), bytes=\(fileBytes, privacy: .public), rate=\(Int(encodedSampleRate.rounded()), privacy: .public), ch=\(encodedChannels, privacy: .public))"
        )
        emitTelemetry(LocalAudioRecordingTelemetryEvent(
            runId: run.runId,
            stage: .recorded,
            startMs: run.startMs,
            stopMs: stopMs,
            audioDurationMs: audioDurationMs,
            fileBytes: fileBytes,
            sampleRate: encodedSampleRate,
            channelCount: encodedChannels
        ))
        onRecordingFinished?(run.tempFileURL, resolvedDurationSec, metrics)
    }

    public func cancelRecording() {
        cancelRecording(reason: "user_cancelled")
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
        let wasActive = state.isActive || priorRun != nil

        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        elapsedSeconds = 0.0
        tapThrottle.reset()
        let summary = cleanupBox.stopAndCloseWriterOnMain(deleteTempFile: true)

        guard wasActive else { return }

        if let priorRun {
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let wallMs = Self.elapsedMs(since: priorRun.recordingStartUptimeNs, nowNs: nowNs)
            let audioMs = (summary?.audioDurationSec ?? 0) > 0 ? (summary!.audioDurationSec * 1000.0) : wallMs
            ObsLog.audioRecorder.info(
                "Local audio recording cancelled (run=\(priorRun.runId, privacy: .public), reason=\(sanitizedReason, privacy: .public), audio_ms=\(String(format: "%.1f", audioMs), privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: priorRun.runId,
                stage: .cancelled,
                reason: sanitizedReason,
                startMs: priorRun.startMs,
                audioDurationMs: audioMs,
                sampleRate: summary?.encodedSampleRate ?? priorRun.sampleRate,
                channelCount: summary?.encodedChannelCount ?? priorRun.channelCount
            ))
        }
        state = .ready
    }

    public func discardTempFile(_ url: URL) {
        guard url.isFileURL else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func openMicrophonePrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

#if DEBUG
    internal func activateSimulatedRecordingForTesting(
        runId: String,
        tempFileURL: URL,
        sampleRate: Double = 48_000,
        channelCount: Int = 1
    ) {
        runGeneration &+= 1
        let gen = runGeneration
        cleanupBox.activeTempFileURL = tempFileURL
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
#endif

    private func registerLifecycleObservers() {
        guard cleanupBox.lifecycleToken == nil else { return }
        cleanupBox.lifecycleToken = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                guard let self, self.state.isActive else { return }
                self.cancelRecording(reason: "app_resign_active")
            },
            onBecomeActive: { [weak self] in
                guard let self, !self.state.isActive, self.state != .requestingPermission else { return }
                _ = self.refreshAvailability()
            },
            onVisibilityChanged: { [weak self] isVisible in
                guard let self, !isVisible, self.state.isActive else { return }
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

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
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
        _ = cleanupBox.stopAndCloseWriterOnMain(deleteTempFile: true)
        tapThrottle.reset()

        runGeneration &+= 1
        let gen = runGeneration
        inputLevel = 0.0
        elapsedSeconds = 0.0

        let tempFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-spoken-\(runId).m4a")
        try? FileManager.default.removeItem(at: tempFileURL)

        let sessionStartUptimeNs = RuntimePerfSampler.monotonicUptimeNanoseconds()

        do {
            let measured = try ObsSignposter.audioRecorder.measure("start") { () throws -> (AVAudioEngine, LocalAudioFileWriter) in
                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let inputFormat = inputNode.outputFormat(forBus: 0)
                guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                    throw LocalAudioRecorderError.noAudioInput
                }

                let writer = try LocalAudioFileWriter(outputURL: tempFileURL, inputFormat: inputFormat)
                cleanupBox.audioEngine = engine
                cleanupBox.writer = writer
                cleanupBox.activeTempFileURL = tempFileURL

                let throttle = tapThrottle
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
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
                cleanupBox.hasInstalledTap = true

                engine.prepare()
                try engine.start()
                return (engine, writer)
            }

            let (engine, writer) = measured.result
            cleanupBox.audioEngine = engine
            cleanupBox.writer = writer
            cleanupBox.activeTempFileURL = tempFileURL
            cleanupBox.configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.runGeneration == gen, self.state == .recording else { return }
                    self.cancelRecording(reason: "audio_configuration_changed")
                }
            }

            let recordingStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            activeRun = ActiveRunContext(
                runId: runId,
                generation: gen,
                tempFileURL: tempFileURL,
                sampleRate: writer.outputSampleRate,
                channelCount: writer.outputChannelCount,
                startMs: measured.elapsedMs,
                recordingStartUptimeNs: recordingStartNs
            )
            cleanupBox.recordingSignpostHandle = ObsSignposter.beginAudioRecorderInterval("recording")
            state = .recording

            ObsLog.audioRecorder.info(
                "Local audio recording started (run=\(runId, privacy: .public), start_ms=\(String(format: "%.1f", measured.elapsedMs), privacy: .public), rate=\(Int(writer.outputSampleRate.rounded()), privacy: .public), ch=\(writer.outputChannelCount, privacy: .public))"
            )
            emitTelemetry(LocalAudioRecordingTelemetryEvent(
                runId: runId,
                stage: .recordingStart,
                startMs: measured.elapsedMs,
                sampleRate: writer.outputSampleRate,
                channelCount: writer.outputChannelCount
            ))
        } catch {
            _ = cleanupBox.stopAndCloseWriterOnMain(deleteTempFile: true)
            discardTempFile(tempFileURL)

            let domain: String
            let code: Int
            let userMessage: String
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
            failCurrentRun(
                runId: runId,
                startMs: nil,
                stopMs: nil,
                audioDurationMs: nil,
                sampleRate: nil,
                channelCount: nil,
                domain: domain,
                code: code,
                message: error.localizedDescription,
                userMessage: userMessage
            )
        }
    }

    private func applyTapMetrics(level: Double, elapsedSeconds nextElapsed: Double, generation: UInt64) {
        guard runGeneration == generation, state == .recording else { return }
        let clampedLevel = level.isFinite ? min(1.0, max(0.0, level)) : 0.0
        if abs(clampedLevel - inputLevel) >= 0.015 || (clampedLevel == 0 && inputLevel != 0) {
            inputLevel = clampedLevel
        }
        let clampedElapsed = nextElapsed.isFinite ? max(0.0, nextElapsed) : 0.0
        if clampedElapsed >= elapsedSeconds {
            elapsedSeconds = clampedElapsed
        }
    }

    private func handleTapWriteError(generation: UInt64, domain: String, code: Int, message: String) {
        guard runGeneration == generation, let run = activeRun, state == .recording else { return }
        let audioDurationMs = Self.elapsedMs(since: run.recordingStartUptimeNs)
        failCurrentRun(
            runId: run.runId,
            startMs: run.startMs,
            stopMs: nil,
            audioDurationMs: audioDurationMs,
            sampleRate: run.sampleRate,
            channelCount: run.channelCount,
            domain: domain,
            code: code,
            message: message,
            userMessage: "本地录音写入中断：\(message)"
        )
    }

    private func failCurrentRun(
        runId: String,
        startMs: Double?,
        stopMs: Double?,
        audioDurationMs: Double?,
        sampleRate: Double?,
        channelCount: Int?,
        domain: String,
        code: Int,
        message: String,
        userMessage: String
    ) {
        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        elapsedSeconds = 0.0
        tapThrottle.reset()
        _ = cleanupBox.stopAndCloseWriterOnMain(deleteTempFile: true)

        let sanitizedMessage = ObsSanitizer.sanitizeText(message, maxLength: 256)
        state = .error(ObsSanitizer.sanitizeText(userMessage, maxLength: 256))

        ObsLog.audioRecorder.error(
            "Local audio recorder error (run=\(runId, privacy: .public), domain=\(domain, privacy: .public), code=\(code, privacy: .public)): \(sanitizedMessage, privacy: .public)"
        )
        emitTelemetry(LocalAudioRecordingTelemetryEvent(
            runId: runId,
            stage: .error,
            startMs: startMs,
            stopMs: stopMs,
            audioDurationMs: audioDurationMs,
            sampleRate: sampleRate,
            channelCount: channelCount,
            errorDomain: domain,
            errorCode: code,
            errorMessage: sanitizedMessage
        ))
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

    internal nonisolated static func normalizedRMSLevel(from buffer: AVAudioPCMBuffer) -> Double {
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
