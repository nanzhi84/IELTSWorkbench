import AVFoundation
import AppKit
import Combine
import Foundation
import IELTSData
import Speech
import os

public enum LocalSpeechAvailabilityState: Equatable, Hashable, Sendable {
    case idle
    case requestingPermission
    case ready
    case recording
    case finalizing
    case speechPermissionDenied
    case microphonePermissionDenied
    case onDeviceUnavailable
    case error(String)

    public var isRecording: Bool { self == .recording }
    public var isFinalizing: Bool { self == .finalizing }
    public var isActive: Bool { self == .recording || self == .finalizing }
    public var isPermissionDenied: Bool { self == .speechPermissionDenied || self == .microphonePermissionDenied }
    public var canStartRecording: Bool {
        switch self {
        case .idle, .ready, .error:
            return true
        case .requestingPermission, .recording, .finalizing, .speechPermissionDenied, .microphonePermissionDenied, .onDeviceUnavailable:
            return false
        }
    }
}

public enum LocalSpeechTelemetryStage: String, Codable, CaseIterable, Hashable, Sendable {
    case authRequest = "auth_request"
    case authDenied = "auth_denied"
    case micDenied = "mic_denied"
    case onDeviceUnavailable = "on_device_unavailable"
    case engineStart = "engine_start"
    case firstPartial = "first_partial"
    case finalized = "finalized"
    case cancelled = "cancelled"
    case error = "error"
}

public struct LocalSpeechRunMetrics: Codable, Equatable, Hashable, Sendable {
    public let runId: String
    public let locale: String
    public let onDevice: Bool
    public let startMs: Double?
    public let firstPartialMs: Double?
    public let finalizeMs: Double?
    public let audioDurationMs: Double?
    public let partialUpdateCount: Int
    public let wordCount: Int
    public let noSpeechDetected: Bool
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        runId: String,
        locale: String = LocalOfflineSpeechRecognizer.enforcedLocaleIdentifier,
        onDevice: Bool = true,
        startMs: Double? = nil,
        firstPartialMs: Double? = nil,
        finalizeMs: Double? = nil,
        audioDurationMs: Double? = nil,
        partialUpdateCount: Int = 0,
        wordCount: Int = 0,
        noSpeechDetected: Bool = false,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.runId = runId
        self.locale = locale
        self.onDevice = onDevice
        self.startMs = startMs
        self.firstPartialMs = firstPartialMs
        self.finalizeMs = finalizeMs
        self.audioDurationMs = audioDurationMs
        self.partialUpdateCount = max(0, partialUpdateCount)
        self.wordCount = max(0, wordCount)
        self.noSpeechDetected = noSpeechDetected
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = extra
        meta["run_id"] = runId
        meta["locale"] = locale
        meta["on_device"] = onDevice ? "1" : "0"
        if let startMs, startMs.isFinite { meta["start_ms"] = String(format: "%.1f", max(0, startMs)) }
        if let firstPartialMs, firstPartialMs.isFinite { meta["first_partial_ms"] = String(format: "%.1f", max(0, firstPartialMs)) }
        if let finalizeMs, finalizeMs.isFinite { meta["finalize_ms"] = String(format: "%.1f", max(0, finalizeMs)) }
        if let audioDurationMs, audioDurationMs.isFinite { meta["audio_duration_ms"] = String(format: "%.1f", max(0, audioDurationMs)) }
        meta["partial_update_count"] = "\(partialUpdateCount)"
        meta["word_count"] = "\(wordCount)"
        meta["no_speech_detected"] = noSpeechDetected ? "1" : "0"
        if let errorDomain, !errorDomain.isEmpty { meta["error_domain"] = errorDomain }
        if let errorCode { meta["error_code"] = "\(errorCode)" }
        if let errorMessage, !errorMessage.isEmpty { meta["error_message"] = errorMessage }
        return meta
    }
}

public struct LocalSpeechTelemetryEvent: Codable, Equatable, Hashable, Sendable {
    public let timestamp: String
    public let runId: String
    public let stage: LocalSpeechTelemetryStage
    public let reason: String?
    public let locale: String
    public let onDevice: Bool
    public let startMs: Double?
    public let firstPartialMs: Double?
    public let finalizeMs: Double?
    public let audioDurationMs: Double?
    public let partialUpdateCount: Int
    public let wordCount: Int
    public let noSpeechDetected: Bool
    public let errorDomain: String?
    public let errorCode: Int?
    public let errorMessage: String?

    public init(
        timestamp: String = ObsTimestamp.nowISO8601(),
        runId: String,
        stage: LocalSpeechTelemetryStage,
        reason: String? = nil,
        locale: String = LocalOfflineSpeechRecognizer.enforcedLocaleIdentifier,
        onDevice: Bool = true,
        startMs: Double? = nil,
        firstPartialMs: Double? = nil,
        finalizeMs: Double? = nil,
        audioDurationMs: Double? = nil,
        partialUpdateCount: Int = 0,
        wordCount: Int = 0,
        noSpeechDetected: Bool = false,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.timestamp = timestamp
        self.runId = runId
        self.stage = stage
        self.reason = reason
        self.locale = locale
        self.onDevice = onDevice
        self.startMs = startMs
        self.firstPartialMs = firstPartialMs
        self.finalizeMs = finalizeMs
        self.audioDurationMs = audioDurationMs
        self.partialUpdateCount = max(0, partialUpdateCount)
        self.wordCount = max(0, wordCount)
        self.noSpeechDetected = noSpeechDetected
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.errorMessage = ObsSanitizer.sanitizeOptionalText(errorMessage, maxLength: 256)
    }

    public var isError: Bool {
        switch stage {
        case .authDenied, .micDenied, .onDeviceUnavailable, .error:
            return true
        case .authRequest, .engineStart, .firstPartial, .finalized, .cancelled:
            return false
        }
    }

    public var durationMs: Int? {
        let raw: Double? = switch stage {
        case .engineStart: startMs
        case .firstPartial: firstPartialMs
        case .finalized: finalizeMs ?? audioDurationMs
        case .cancelled: audioDurationMs
        case .authRequest, .authDenied, .micDenied, .onDeviceUnavailable, .error: audioDurationMs ?? startMs
        }
        guard let raw, raw.isFinite else { return nil }
        return max(0, Int(raw.rounded()))
    }

    public var metrics: LocalSpeechRunMetrics {
        LocalSpeechRunMetrics(
            runId: runId,
            locale: locale,
            onDevice: onDevice,
            startMs: startMs,
            firstPartialMs: firstPartialMs,
            finalizeMs: finalizeMs,
            audioDurationMs: audioDurationMs,
            partialUpdateCount: partialUpdateCount,
            wordCount: wordCount,
            noSpeechDetected: noSpeechDetected,
            errorDomain: errorDomain,
            errorCode: errorCode,
            errorMessage: errorMessage
        )
    }

    public func toObservabilityMeta(extra: [String: String] = [:]) -> [String: String] {
        var meta = metrics.toObservabilityMeta(extra: extra)
        meta["stage"] = stage.rawValue
        if let reason, !reason.isEmpty { meta["reason"] = reason }
        return meta
    }
}

private enum LocalOfflineSpeechError: LocalizedError {
    case noAudioInput
    case recognizerUnavailable

    var domain: String { "LocalOfflineSpeechRecognizer" }

    var code: Int {
        switch self {
        case .noAudioInput: return -1
        case .recognizerUnavailable: return -2
        }
    }

    var errorDescription: String? {
        switch self {
        case .noAudioInput:
            return "未检测到可用的麦克风输入设备，请检查系统音频输入设置。"
        case .recognizerUnavailable:
            return "离线英语语音识别服务当前不可用，请稍后重试。"
        }
    }
}

private final class AudioLevelThrottleGate: @unchecked Sendable {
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

private final class SpeechSessionCleanupBox: @unchecked Sendable {
    var audioEngine: AVAudioEngine?
    var hasInstalledTap = false
    var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    var recognitionTask: SFSpeechRecognitionTask?
    var configChangeObserver: NSObjectProtocol?
    var lifecycleToken: UInt64?
    var recordingSignpostState: OSSignpostIntervalState?
    var finalizeSignpostState: OSSignpostIntervalState?
    let asyncSignposter: OSSignposter

    init(asyncSignposter: OSSignposter) {
        self.asyncSignposter = asyncSignposter
    }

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
        guard let state = recordingSignpostState else { return }
        recordingSignpostState = nil
        asyncSignposter.endInterval("recording", state)
    }

    func endFinalizeIntervalOnMain() {
        guard let state = finalizeSignpostState else { return }
        finalizeSignpostState = nil
        asyncSignposter.endInterval("finalize", state)
    }

    func teardownAllOnMain(cancelTask: Bool) {
        stopAudioCaptureOnMain()
        recognitionRequest?.endAudio()
        if cancelTask {
            recognitionTask?.cancel()
        }
        recognitionTask = nil
        recognitionRequest = nil
        endRecordingIntervalOnMain()
        endFinalizeIntervalOnMain()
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
public final class LocalOfflineSpeechRecognizer: ObservableObject {
    public nonisolated static let enforcedLocaleIdentifier = "en-US"
    public nonisolated static let defaultFinalizeSettleDuration: TimeInterval = 0.6
    private nonisolated static let maxFinalizeWaitDuration: TimeInterval = 1.5
    private nonisolated static let inputLevelPublishIntervalNs: UInt64 = 50_000_000

    private nonisolated static let logger = ObsLog.logger(category: "OfflineSpeechRecognizer")

    @Published public private(set) var state: LocalSpeechAvailabilityState = .idle
    @Published public private(set) var partialTranscript: String = ""
    @Published public private(set) var finalTranscript: String = ""
    @Published public private(set) var inputLevel: Double = 0.0

    public var onFinalTranscript: ((String, LocalSpeechRunMetrics) -> Void)?
    public var onTelemetryEvent: ((LocalSpeechTelemetryEvent) -> Void)?

    public let finalizeSettleDuration: TimeInterval
    public var localeIdentifier: String { Self.enforcedLocaleIdentifier }
    public var isRecording: Bool { state == .recording }
    public var isFinalizing: Bool { state == .finalizing }
    public var isActive: Bool { state.isActive }

    private struct ActiveRunContext {
        let runId: String
        let generation: UInt64
        var startMs: Double?
        var recordingStartUptimeNs: UInt64
        var finalizeStartUptimeNs: UInt64?
        var firstPartialMs: Double?
        var audioDurationMs: Double?
        var partialUpdateCount: Int = 0
        var latestTranscript: String = ""
        var didEmitFirstPartial: Bool = false
    }

    private let startSignposter = ObsSignposter(category: "OfflineSpeech")
    private let asyncSignposter = OSSignposter(subsystem: ObsLog.subsystem, category: "OfflineSpeech")
    private let cleanupBox: SpeechSessionCleanupBox
    private let levelThrottle = AudioLevelThrottleGate()
    private let autoCancelOnLifecycleLoss: Bool

    private var cachedRecognizer: SFSpeechRecognizer?
    private var activeRun: ActiveRunContext?
    private var runGeneration: UInt64 = 0
    private var permissionGeneration: UInt64 = 0
    private var permissionTask: Task<Void, Never>?
    private var finalizeTask: Task<Void, Never>?

    public init(
        finalizeSettleDuration: TimeInterval = LocalOfflineSpeechRecognizer.defaultFinalizeSettleDuration,
        autoCancelOnLifecycleLoss: Bool = true
    ) {
        let clampedSettle = finalizeSettleDuration.isFinite
            ? min(Self.maxFinalizeWaitDuration, max(0.15, finalizeSettleDuration))
            : Self.defaultFinalizeSettleDuration
        self.finalizeSettleDuration = clampedSettle
        self.autoCancelOnLifecycleLoss = autoCancelOnLifecycleLoss
        self.cleanupBox = SpeechSessionCleanupBox(asyncSignposter: asyncSignposter)
        if autoCancelOnLifecycleLoss {
            registerLifecycleObservers()
        }
        _ = refreshAvailability()
    }

    deinit {
        permissionTask?.cancel()
        finalizeTask?.cancel()
        let box = cleanupBox
        dsRunOnMain {
            box.teardownAllOnMain(cancelTask: true)
            box.unregisterLifecycleOnMain()
        }
    }

    public nonisolated static func countWords(in transcript: String) -> Int {
        transcript.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    @discardableResult
    public func refreshAvailability() -> LocalSpeechAvailabilityState {
        guard !state.isActive && state != .requestingPermission else { return state }
        guard let recognizer = resolveEnforcedRecognizer(), recognizer.supportsOnDeviceRecognition else {
            state = .onDeviceUnavailable
            return state
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            state = .microphonePermissionDenied
            return state
        case .notDetermined, .authorized:
            break
        @unknown default:
            state = .microphonePermissionDenied
            return state
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .denied, .restricted:
            state = .speechPermissionDenied
            return state
        case .authorized:
            let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            state = micAuthorized ? .ready : .idle
            return state
        case .notDetermined:
            state = .idle
            return state
        @unknown default:
            state = .speechPermissionDenied
            return state
        }
    }

    @discardableResult
    public func requestPermissions() async -> Bool {
        if state.isActive { return true }
        guard state != .requestingPermission else { return false }
        return await performPermissionRequest()
    }

    private func performPermissionRequest() async -> Bool {
        let runId = UUID().uuidString.lowercased()
        guard let recognizer = resolveEnforcedRecognizer(), recognizer.supportsOnDeviceRecognition else {
            handleOnDeviceUnavailable(runId: runId, reason: "preflight_unsupported")
            return false
        }

        permissionGeneration &+= 1
        let expectedPermGen = permissionGeneration
        state = .requestingPermission

        let micAuthorized = await ensureMicrophoneAuthorization(runId: runId, expectedPermGen: expectedPermGen)
        guard !Task.isCancelled, permissionGeneration == expectedPermGen else { return false }
        guard micAuthorized else { return false }

        let speechAuthorized = await ensureSpeechAuthorization(runId: runId, expectedPermGen: expectedPermGen)
        guard !Task.isCancelled, permissionGeneration == expectedPermGen else { return false }
        guard speechAuthorized else { return false }

        guard let verifiedRecognizer = resolveEnforcedRecognizer(), verifiedRecognizer.supportsOnDeviceRecognition else {
            handleOnDeviceUnavailable(runId: runId, reason: "post_auth_unsupported")
            return false
        }
        state = .ready
        return true
    }

    public func startRecording() {
        startRecording(autoStartAfterPermission: false)
    }

    public func startRecording(autoStartAfterPermission: Bool) {
        guard state != .recording && state != .requestingPermission else { return }
        if state == .finalizing {
            cancelRecording(reason: "superseded_by_new_recording")
        }

        let runId = UUID().uuidString.lowercased()
        guard let recognizer = resolveEnforcedRecognizer(), recognizer.supportsOnDeviceRecognition else {
            handleOnDeviceUnavailable(runId: runId, reason: "start_unsupported")
            return
        }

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

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        switch speechStatus {
        case .denied, .restricted:
            handleSpeechDenied(runId: runId, reason: "status_\(speechStatus.rawValue)")
            return
        case .notDetermined:
            launchPermissionFlow(autoStartAfterPermission: autoStartAfterPermission)
            return
        case .authorized:
            break
        @unknown default:
            handleSpeechDenied(runId: runId, reason: "status_unknown")
            return
        }

        beginEngineSession(using: recognizer, runId: runId)
    }

    public func finishRecording() {
        guard state == .recording, var run = activeRun else { return }

        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        run.audioDurationMs = Self.elapsedMs(since: run.recordingStartUptimeNs, nowNs: nowNs)
        run.finalizeStartUptimeNs = nowNs
        activeRun = run

        state = .finalizing
        inputLevel = 0.0
        levelThrottle.reset()

        cleanupBox.stopAudioCaptureOnMain()
        cleanupBox.endRecordingIntervalOnMain()
        cleanupBox.finalizeSignpostState = asyncSignposter.beginInterval("finalize", id: asyncSignposter.makeSignpostID())
        cleanupBox.recognitionRequest?.endAudio()

        Self.logger.info(
            "Offline speech finalizing (run=\(run.runId, privacy: .public), audio_ms=\(String(format: "%.1f", run.audioDurationMs ?? 0), privacy: .public), partials=\(run.partialUpdateCount, privacy: .public))"
        )

        scheduleFinalizeSettleTask(generation: run.generation, delaySeconds: finalizeSettleDuration)
    }

    public func cancelRecording() {
        cancelRecording(reason: "user_cancelled")
    }

    public func cancelRecording(reason: String) {
        let sanitizedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "user_cancelled" : reason

        if state == .requestingPermission {
            permissionGeneration &+= 1
            permissionTask?.cancel()
            permissionTask = nil
            let runId = UUID().uuidString.lowercased()
            state = .idle
            _ = refreshAvailability()
            Self.logger.info("Offline speech permission flow cancelled (reason=\(sanitizedReason, privacy: .public))")
            emitTelemetry(LocalSpeechTelemetryEvent(
                runId: runId,
                stage: .cancelled,
                reason: sanitizedReason,
                locale: Self.enforcedLocaleIdentifier,
                onDevice: true
            ))
            return
        }

        let priorRun = activeRun
        let wasActive = state.isActive || priorRun != nil

        finalizeTask?.cancel()
        finalizeTask = nil
        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        levelThrottle.reset()
        cleanupBox.teardownAllOnMain(cancelTask: true)

        guard wasActive else { return }

        partialTranscript = ""
        if let priorRun {
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let audioMs = priorRun.audioDurationMs ?? Self.elapsedMs(since: priorRun.recordingStartUptimeNs, nowNs: nowNs)
            let finalizeMs = priorRun.finalizeStartUptimeNs.map { Self.elapsedMs(since: $0, nowNs: nowNs) }
            let wordCount = Self.countWords(in: priorRun.latestTranscript)
            Self.logger.info(
                "Offline speech cancelled (run=\(priorRun.runId, privacy: .public), reason=\(sanitizedReason, privacy: .public), audio_ms=\(String(format: "%.1f", audioMs), privacy: .public), words=\(wordCount, privacy: .public))"
            )
            emitTelemetry(LocalSpeechTelemetryEvent(
                runId: priorRun.runId,
                stage: .cancelled,
                reason: sanitizedReason,
                locale: Self.enforcedLocaleIdentifier,
                onDevice: true,
                startMs: priorRun.startMs,
                firstPartialMs: priorRun.firstPartialMs,
                finalizeMs: finalizeMs,
                audioDurationMs: audioMs,
                partialUpdateCount: priorRun.partialUpdateCount,
                wordCount: wordCount,
                noSpeechDetected: wordCount == 0
            ))
        }
        state = .ready
    }

    public func resetTranscript() {
        guard !state.isActive else { return }
        partialTranscript = ""
        finalTranscript = ""
    }

    public func openMicrophonePrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    public func openSpeechRecognitionPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") else { return }
        NSWorkspace.shared.open(url)
    }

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

    private func resolveEnforcedRecognizer() -> SFSpeechRecognizer? {
        if let cached = cachedRecognizer, cached.supportsOnDeviceRecognition {
            return cached
        }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: Self.enforcedLocaleIdentifier))
        cachedRecognizer = recognizer
        return recognizer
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

    private func ensureMicrophoneAuthorization(runId: String, expectedPermGen: UInt64) async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .denied, .restricted:
            handleMicrophoneDenied(runId: runId, reason: "status_\(status.rawValue)")
            return false
        case .notDetermined:
            Self.logger.info("Requesting microphone authorization (run=\(runId, privacy: .public))")
            emitTelemetry(LocalSpeechTelemetryEvent(
                runId: runId,
                stage: .authRequest,
                reason: "microphone",
                locale: Self.enforcedLocaleIdentifier,
                onDevice: true
            ))
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled, permissionGeneration == expectedPermGen else { return false }
            if !granted {
                handleMicrophoneDenied(runId: runId, reason: "prompt_denied")
            }
            return granted
        @unknown default:
            handleMicrophoneDenied(runId: runId, reason: "status_unknown")
            return false
        }
    }

    private func ensureSpeechAuthorization(runId: String, expectedPermGen: UInt64) async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return true
        case .denied, .restricted:
            handleSpeechDenied(runId: runId, reason: "status_\(status.rawValue)")
            return false
        case .notDetermined:
            Self.logger.info("Requesting speech recognition authorization (run=\(runId, privacy: .public), locale=\(Self.enforcedLocaleIdentifier, privacy: .public))")
            emitTelemetry(LocalSpeechTelemetryEvent(
                runId: runId,
                stage: .authRequest,
                reason: "speech_recognition",
                locale: Self.enforcedLocaleIdentifier,
                onDevice: true
            ))
            let resolved = await Self.requestSpeechRecognitionAuthorization()
            guard !Task.isCancelled, permissionGeneration == expectedPermGen else { return false }
            if resolved != .authorized {
                handleSpeechDenied(runId: runId, reason: "prompt_status_\(resolved.rawValue)")
                return false
            }
            return true
        @unknown default:
            handleSpeechDenied(runId: runId, reason: "status_unknown")
            return false
        }
    }

    private nonisolated static func requestSpeechRecognitionAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func handleOnDeviceUnavailable(runId: String, reason: String) {
        state = .onDeviceUnavailable
        Self.logger.warning(
            "Offline en-US speech recognition unavailable (run=\(runId, privacy: .public), reason=\(reason, privacy: .public)); refusing cloud fallback"
        )
        emitTelemetry(LocalSpeechTelemetryEvent(
            runId: runId,
            stage: .onDeviceUnavailable,
            reason: reason,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true
        ))
    }

    private func handleMicrophoneDenied(runId: String, reason: String) {
        state = .microphonePermissionDenied
        Self.logger.warning("Microphone authorization denied (run=\(runId, privacy: .public), reason=\(reason, privacy: .public))")
        emitTelemetry(LocalSpeechTelemetryEvent(
            runId: runId,
            stage: .micDenied,
            reason: reason,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true
        ))
    }

    private func handleSpeechDenied(runId: String, reason: String) {
        state = .speechPermissionDenied
        Self.logger.warning("Speech recognition authorization denied (run=\(runId, privacy: .public), reason=\(reason, privacy: .public))")
        emitTelemetry(LocalSpeechTelemetryEvent(
            runId: runId,
            stage: .authDenied,
            reason: reason,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true
        ))
    }

    private func beginEngineSession(using recognizer: SFSpeechRecognizer, runId: String) {
        guard recognizer.supportsOnDeviceRecognition else {
            handleOnDeviceUnavailable(runId: runId, reason: "session_start_unsupported")
            return
        }
        guard recognizer.isAvailable else {
            let err = LocalOfflineSpeechError.recognizerUnavailable
            failCurrentRun(
                runId: runId,
                run: nil,
                startMs: nil,
                domain: err.domain,
                code: err.code,
                message: err.localizedDescription,
                userMessage: err.localizedDescription
            )
            return
        }

        finalizeTask?.cancel()
        finalizeTask = nil
        cleanupBox.teardownAllOnMain(cancelTask: true)
        levelThrottle.reset()

        runGeneration &+= 1
        let gen = runGeneration
        partialTranscript = ""
        finalTranscript = ""
        inputLevel = 0.0

        do {
            let measured = try startSignposter.measure("start") { () throws -> (AVAudioEngine, SFSpeechAudioBufferRecognitionRequest, SFSpeechRecognitionTask) in
                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let inputFormat = inputNode.outputFormat(forBus: 0)
                guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                    throw LocalOfflineSpeechError.noAudioInput
                }

                let request = SFSpeechAudioBufferRecognitionRequest()
                // Strict offline & anti-bias redlines: never fall back to cloud, never bias contextualStrings.
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = true
                request.contextualStrings = []
                request.taskHint = .dictation

                let requestBox = UncheckedSendableBox(request)
                let throttle = levelThrottle
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                    requestBox.value.append(buffer)
                    let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                    guard throttle.shouldEmit(nowNs: nowNs, minIntervalNs: Self.inputLevelPublishIntervalNs) else { return }
                    let level = Self.normalizedRMSLevel(from: buffer)
                    Task { @MainActor [weak self] in
                        self?.applyInputLevel(level, generation: gen)
                    }
                }
                cleanupBox.audioEngine = engine
                cleanupBox.hasInstalledTap = true

                engine.prepare()
                try engine.start()

                let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    let transcript = result?.bestTranscription.formattedString
                    let isFinal = result?.isFinal ?? false
                    let errorTuple: (domain: String, code: Int, message: String)? = error.map { err in
                        let nsErr = err as NSError
                        return (nsErr.domain, nsErr.code, ObsSanitizer.sanitizeText(nsErr.localizedDescription, maxLength: 256))
                    }
                    Task { @MainActor [weak self] in
                        self?.handleRecognitionCallback(
                            generation: gen,
                            transcript: transcript,
                            isFinal: isFinal,
                            errorInfo: errorTuple
                        )
                    }
                }
                return (engine, request, task)
            }

            let (engine, request, task) = measured.result
            cleanupBox.audioEngine = engine
            cleanupBox.recognitionRequest = request
            cleanupBox.recognitionTask = task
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

            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            activeRun = ActiveRunContext(
                runId: runId,
                generation: gen,
                startMs: measured.elapsedMs,
                recordingStartUptimeNs: nowNs
            )
            cleanupBox.recordingSignpostState = asyncSignposter.beginInterval("recording", id: asyncSignposter.makeSignpostID())
            state = .recording

            Self.logger.info(
                "Offline speech engine started (run=\(runId, privacy: .public), locale=\(Self.enforcedLocaleIdentifier, privacy: .public), on_device=true, start_ms=\(String(format: "%.1f", measured.elapsedMs), privacy: .public))"
            )
            emitTelemetry(LocalSpeechTelemetryEvent(
                runId: runId,
                stage: .engineStart,
                locale: Self.enforcedLocaleIdentifier,
                onDevice: true,
                startMs: measured.elapsedMs
            ))
        } catch {
            cleanupBox.teardownAllOnMain(cancelTask: true)
            let domain: String
            let code: Int
            let userMessage: String
            if let localErr = error as? LocalOfflineSpeechError {
                domain = localErr.domain
                code = localErr.code
                userMessage = localErr.localizedDescription
            } else {
                let nsErr = error as NSError
                domain = nsErr.domain
                code = nsErr.code
                userMessage = "无法启动本地麦克风或离线语音识别：\(ObsSanitizer.sanitizeText(nsErr.localizedDescription, maxLength: 160))"
            }
            failCurrentRun(
                runId: runId,
                run: nil,
                startMs: nil,
                domain: domain,
                code: code,
                message: error.localizedDescription,
                userMessage: userMessage
            )
        }
    }

    private func applyInputLevel(_ level: Double, generation: UInt64) {
        guard runGeneration == generation, state == .recording else { return }
        let clamped = level.isFinite ? min(1.0, max(0.0, level)) : 0.0
        if abs(clamped - inputLevel) >= 0.015 || (clamped == 0 && inputLevel != 0) {
            inputLevel = clamped
        }
    }

    private func handleRecognitionCallback(
        generation: UInt64,
        transcript: String?,
        isFinal: Bool,
        errorInfo: (domain: String, code: Int, message: String)?
    ) {
        guard generation == runGeneration, var run = activeRun, state.isActive else { return }

        if let rawTranscript = transcript {
            let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let previousTranscript = run.latestTranscript
            run.partialUpdateCount += 1

            if !trimmed.isEmpty {
                run.latestTranscript = trimmed
                partialTranscript = trimmed
                if !run.didEmitFirstPartial {
                    run.didEmitFirstPartial = true
                    let firstMs = Self.elapsedMs(since: run.recordingStartUptimeNs)
                    run.firstPartialMs = firstMs
                    let words = Self.countWords(in: trimmed)
                    Self.logger.debug(
                        "Offline speech first partial (run=\(run.runId, privacy: .public), first_partial_ms=\(String(format: "%.1f", firstMs), privacy: .public), words=\(words, privacy: .public), text=\(trimmed, privacy: .private))"
                    )
                    emitTelemetry(LocalSpeechTelemetryEvent(
                        runId: run.runId,
                        stage: .firstPartial,
                        locale: Self.enforcedLocaleIdentifier,
                        onDevice: true,
                        startMs: run.startMs,
                        firstPartialMs: firstMs,
                        partialUpdateCount: run.partialUpdateCount,
                        wordCount: words,
                        noSpeechDetected: false
                    ))
                }
            }
            activeRun = run

            if state == .finalizing {
                if isFinal {
                    completeFinalization(generation: generation, reason: "is_final", cancelUnderlyingTask: false)
                    return
                }
                if !trimmed.isEmpty && trimmed != previousTranscript, let finalizeStart = run.finalizeStartUptimeNs {
                    let alreadyWaitedSec = Self.elapsedMs(since: finalizeStart) / 1000.0
                    let remainingCap = Self.maxFinalizeWaitDuration - alreadyWaitedSec
                    if remainingCap > 0.05 {
                        scheduleFinalizeSettleTask(generation: generation, delaySeconds: min(finalizeSettleDuration, remainingCap))
                    } else {
                        completeFinalization(generation: generation, reason: "settle_cap_reached", cancelUnderlyingTask: true)
                        return
                    }
                }
            } else if state == .recording && isFinal {
                let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                run.audioDurationMs = Self.elapsedMs(since: run.recordingStartUptimeNs, nowNs: nowNs)
                run.finalizeStartUptimeNs = nowNs
                activeRun = run
                cleanupBox.stopAudioCaptureOnMain()
                cleanupBox.endRecordingIntervalOnMain()
                inputLevel = 0.0
                levelThrottle.reset()
                completeFinalization(generation: generation, reason: "recognizer_auto_final", cancelUnderlyingTask: false)
                return
            }
        }

        if let errorInfo {
            let currentRun = activeRun ?? run
            if state == .finalizing {
                if !currentRun.latestTranscript.isEmpty {
                    Self.logger.debug(
                        "Offline speech trailing error after transcript captured (run=\(currentRun.runId, privacy: .public), domain=\(errorInfo.domain, privacy: .public), code=\(errorInfo.code, privacy: .public))"
                    )
                    completeFinalization(generation: generation, reason: "finalized_with_trailing_error", cancelUnderlyingTask: true)
                    return
                }
                if Self.isBenignNoSpeechOrCancelError(domain: errorInfo.domain, code: errorInfo.code, message: errorInfo.message) {
                    Self.logger.info(
                        "Offline speech finalized with no speech detected (run=\(currentRun.runId, privacy: .public), domain=\(errorInfo.domain, privacy: .public), code=\(errorInfo.code, privacy: .public))"
                    )
                    completeFinalization(generation: generation, reason: "no_speech_detected", cancelUnderlyingTask: true)
                    return
                }
            }

            if Self.isBenignNoSpeechOrCancelError(domain: errorInfo.domain, code: errorInfo.code, message: errorInfo.message)
                && state == .recording && currentRun.latestTranscript.isEmpty {
                Self.logger.info(
                    "Offline speech ended with no speech detected (run=\(currentRun.runId, privacy: .public), domain=\(errorInfo.domain, privacy: .public), code=\(errorInfo.code, privacy: .public))"
                )
                let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                var updated = currentRun
                updated.audioDurationMs = Self.elapsedMs(since: updated.recordingStartUptimeNs, nowNs: nowNs)
                updated.finalizeStartUptimeNs = nowNs
                activeRun = updated
                cleanupBox.stopAudioCaptureOnMain()
                cleanupBox.endRecordingIntervalOnMain()
                inputLevel = 0.0
                levelThrottle.reset()
                completeFinalization(generation: generation, reason: "no_speech_detected", cancelUnderlyingTask: true)
                return
            }

            failCurrentRun(
                runId: currentRun.runId,
                run: currentRun,
                startMs: currentRun.startMs,
                domain: errorInfo.domain,
                code: errorInfo.code,
                message: errorInfo.message,
                userMessage: "离线语音识别中断：\(errorInfo.message)"
            )
        }
    }

    private func scheduleFinalizeSettleTask(generation: UInt64, delaySeconds: TimeInterval) {
        finalizeTask?.cancel()
        let clampedDelay = max(0.05, delaySeconds)
        let delayNs = UInt64(clampedDelay * 1_000_000_000.0)
        finalizeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.runGeneration == generation, self.state == .finalizing else { return }
            self.completeFinalization(generation: generation, reason: "settle_timeout", cancelUnderlyingTask: true)
        }
    }

    private func completeFinalization(generation: UInt64, reason: String, cancelUnderlyingTask: Bool) {
        guard generation == runGeneration, let run = activeRun else { return }

        finalizeTask?.cancel()
        finalizeTask = nil
        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        levelThrottle.reset()

        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let audioDurationMs = run.audioDurationMs ?? Self.elapsedMs(since: run.recordingStartUptimeNs, nowNs: nowNs)
        let finalizeMs = run.finalizeStartUptimeNs.map { Self.elapsedMs(since: $0, nowNs: nowNs) } ?? 0.0

        cleanupBox.teardownAllOnMain(cancelTask: cancelUnderlyingTask)

        let resolvedTranscript = run.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordCount = Self.countWords(in: resolvedTranscript)
        let noSpeech = wordCount == 0

        partialTranscript = resolvedTranscript
        finalTranscript = resolvedTranscript
        state = .ready

        let metrics = LocalSpeechRunMetrics(
            runId: run.runId,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true,
            startMs: run.startMs,
            firstPartialMs: run.firstPartialMs,
            finalizeMs: finalizeMs,
            audioDurationMs: audioDurationMs,
            partialUpdateCount: run.partialUpdateCount,
            wordCount: wordCount,
            noSpeechDetected: noSpeech
        )

        Self.logger.info(
            "Offline speech finalized (run=\(run.runId, privacy: .public), reason=\(reason, privacy: .public), audio_ms=\(String(format: "%.1f", audioDurationMs), privacy: .public), finalize_ms=\(String(format: "%.1f", finalizeMs), privacy: .public), partials=\(run.partialUpdateCount, privacy: .public), words=\(wordCount, privacy: .public), no_speech=\(noSpeech, privacy: .public), transcript=\(resolvedTranscript, privacy: .private))"
        )

        emitTelemetry(LocalSpeechTelemetryEvent(
            runId: run.runId,
            stage: .finalized,
            reason: reason,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true,
            startMs: run.startMs,
            firstPartialMs: run.firstPartialMs,
            finalizeMs: finalizeMs,
            audioDurationMs: audioDurationMs,
            partialUpdateCount: run.partialUpdateCount,
            wordCount: wordCount,
            noSpeechDetected: noSpeech
        ))

        onFinalTranscript?(resolvedTranscript, metrics)
    }

    private func failCurrentRun(
        runId: String,
        run: ActiveRunContext?,
        startMs: Double?,
        domain: String,
        code: Int,
        message: String,
        userMessage: String
    ) {
        finalizeTask?.cancel()
        finalizeTask = nil
        runGeneration &+= 1
        activeRun = nil
        inputLevel = 0.0
        levelThrottle.reset()
        cleanupBox.teardownAllOnMain(cancelTask: true)

        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let audioDurationMs = run.map { $0.audioDurationMs ?? Self.elapsedMs(since: $0.recordingStartUptimeNs, nowNs: nowNs) }
        let finalizeMs = run?.finalizeStartUptimeNs.map { Self.elapsedMs(since: $0, nowNs: nowNs) }
        let wordCount = run.map { Self.countWords(in: $0.latestTranscript) } ?? 0
        let sanitizedMessage = ObsSanitizer.sanitizeText(message, maxLength: 256)

        state = .error(ObsSanitizer.sanitizeText(userMessage, maxLength: 256))

        Self.logger.error(
            "Offline speech error (run=\(runId, privacy: .public), domain=\(domain, privacy: .public), code=\(code, privacy: .public), words=\(wordCount, privacy: .public)): \(sanitizedMessage, privacy: .public)"
        )

        emitTelemetry(LocalSpeechTelemetryEvent(
            runId: runId,
            stage: .error,
            locale: Self.enforcedLocaleIdentifier,
            onDevice: true,
            startMs: startMs,
            firstPartialMs: run?.firstPartialMs,
            finalizeMs: finalizeMs,
            audioDurationMs: audioDurationMs,
            partialUpdateCount: run?.partialUpdateCount ?? 0,
            wordCount: wordCount,
            noSpeechDetected: wordCount == 0,
            errorDomain: domain,
            errorCode: code,
            errorMessage: sanitizedMessage
        ))
    }

    private func emitTelemetry(_ event: LocalSpeechTelemetryEvent) {
        onTelemetryEvent?(event)
    }

    private nonisolated static func elapsedMs(
        since startUptimeNs: UInt64,
        nowNs: UInt64 = RuntimePerfSampler.monotonicUptimeNanoseconds()
    ) -> Double {
        guard nowNs >= startUptimeNs else { return 0 }
        return Double(nowNs - startUptimeNs) / 1_000_000.0
    }

    private nonisolated static func normalizedRMSLevel(from buffer: AVAudioPCMBuffer) -> Double {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData else { return 0.0 }
        let samples = channelData[0]
        var sumSquares = 0.0
        for idx in 0..<frameLength {
            let sample = Double(samples[idx])
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Double(frameLength))
        guard rms.isFinite && rms > 1e-7 else { return 0.0 }
        let db = 20.0 * log10(rms)
        let normalized = (db + 50.0) / 42.0
        return min(1.0, max(0.0, normalized))
    }

    private nonisolated static func isBenignNoSpeechOrCancelError(domain: String, code: Int, message: String) -> Bool {
        if domain == "kAFAssistantErrorDomain" || domain == "kLSRErrorDomain" {
            if code == 1110 || code == 203 || code == 216 || code == 301 || code == 1101 {
                return true
            }
        }
        let lower = message.lowercased()
        return lower.contains("no speech") || lower.contains("canceled") || lower.contains("cancelled")
    }
}
