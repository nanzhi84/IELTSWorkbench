import IELTSData
import SwiftUI

struct SpokenDrillStageView: View {
    struct PreviewRecordingOverride: Equatable {
        let level: Double
        let elapsedSeconds: Double
    }

    let drill: PreparedReviewDrill
    let payload: SpokenRetellPayload
    let pendingDraft: SpokenRecordingDraft?
    let isSavingDraft: Bool
    let isRequeueRetry: Bool
    let isLastQueueItem: Bool
    let isHoldingSpace: Bool
    let tooShortMessage: String?
    @ObservedObject var recorder: LocalAudioRecorder
    @ObservedObject var audioController: DrillClipAudioController
    var previewRecordingOverride: PreviewRecordingOverride? = nil
    let onToggleQuestionAudio: () -> Void
    let onTogglePreviousUserAudio: () -> Void
    let onToggleDraftAudio: () -> Void
    let onToggleRecordingClick: () -> Void
    let onCancelRecording: () -> Void
    let onRerecordDraft: () -> Void
    let onSaveDraft: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var observabilityRecorder
    @State private var isMicButtonHovered = false

    private var questionTrackKey: String { "speaking-question:\(drill.id)" }
    private var previousAudioTrackKey: String { "speaking-previous:\(drill.id)" }

    private var trimmedAgyFeedback: String? {
        guard drill.record.reviewStatus == .retry else { return nil }
        return drill.record.agyFeedback.dsNonEmpty
    }

    private var effectiveRecorderState: LocalAudioRecorderState {
        previewRecordingOverride != nil ? .recording : recorder.state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            if isRequeueRetry {
                VerificationRetryBadge()
            }

            examinerQuestionSection

            semanticOutlineSection

            if let feedback = trimmedAgyFeedback {
                retryFeedbackSection(feedback: feedback)
            }

            recordingActionSection
        }
        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
    }

    @ViewBuilder
    private var examinerQuestionSection: some View {
        let isPlayingQuestion = audioController.isPlayingTrack(questionTrackKey)
        let isLoadingQuestion = audioController.isLoadingTrack(questionTrackKey)
        let questionError = audioController.errorMessage(for: questionTrackKey)
        let cueLines = drill.speakingCueCardLines

        if !drill.examinerQuestion.isEmpty || drill.questionAudioURL != nil {
            VerificationLabeledSection("Part \(drill.speakingTurnPart)", spacing: DS.Space.s2) {
                if drill.questionAudioURL != nil {
                    shortAudioButton(
                        isPlaying: isPlayingQuestion,
                        isLoading: isLoadingQuestion,
                        isDisabled: isSavingDraft,
                        playTitle: "重播考官问题",
                        pauseTitle: "暂停考官原音",
                        tooltip: "重播考官问题",
                        action: onToggleQuestionAudio
                    )
                }
            } content: {
                if drill.speakingTurnPart == 2 && cueLines.count > 1 {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        Text(cueLines[0])
                            .font(DS.Font.title)
                            .foregroundStyle(DS.Color.ink)
                            .lineSpacing(DS.Font.lineSpacingTitle)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            ForEach(Array(cueLines.dropFirst().enumerated()), id: \.offset) { _, rawLine in
                                let cleaned = rawLine.cleanedCueBulletLine
                                if !cleaned.isEmpty {
                                    Text(cleaned).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.leading, DS.Space.s6)
                    }
                } else if !drill.examinerQuestion.isEmpty {
                    Text(drill.examinerQuestion)
                        .font(DS.Font.title)
                        .foregroundStyle(DS.Color.ink)
                        .lineSpacing(DS.Font.lineSpacingTitle)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if let questionError, !questionError.isEmpty {
                    Text(questionError)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
            }
        }
    }

    private var semanticOutlineSection: some View {
        let points = payload.semanticPointsZh.compactMap(\.dsNonEmpty)
        return VerificationLabeledSection("复述语义", spacing: DS.Space.s2) {
            if points.count == 1 {
                Text(points[0])
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
                    .lineSpacing(DS.Font.lineSpacingReading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else if points.count >= 2 {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(points.enumerated()), id: \.offset) { idx, point in
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            Text("\(idx + 1).")
                                .font(DS.Font.bodyStrongTabular)
                                .foregroundStyle(DS.Color.inkSecondary)
                                .frame(width: DS.Space.s4, alignment: .leading)
                                .fixedSize()
                            Text(point)
                                .font(DS.Font.reading)
                                .foregroundStyle(DS.Color.ink)
                                .lineSpacing(DS.Font.lineSpacingReading)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func retryFeedbackSection(feedback: String) -> some View {
        let isPlayingPrevious = audioController.isPlayingTrack(previousAudioTrackKey)
        let isLoadingPrevious = audioController.isLoadingTrack(previousAudioTrackKey)
        let previousError = audioController.errorMessage(for: previousAudioTrackKey)

        return VerificationLabeledSection("上轮 AGY 反馈", spacing: DS.Space.s2) {
            if drill.previousUserAudioURL != nil {
                shortAudioButton(
                    isPlaying: isPlayingPrevious,
                    isLoading: isLoadingPrevious,
                    isDisabled: isSavingDraft,
                    playTitle: "试听上轮录音",
                    pauseTitle: "暂停上轮录音",
                    tooltip: "试听上轮录音",
                    action: onTogglePreviousUserAudio
                )
            }
        } content: {
            Text(feedback)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let previousError, !previousError.isEmpty {
                Text(previousError)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
        }
    }

    @ViewBuilder
    private var recordingActionSection: some View {
        Group {
            if let draft = pendingDraft {
                draftReviewSection(draft)
                    .transition(.opacity)
            } else {
                liveRecordingSection
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: pendingDraft?.id)
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: effectiveRecorderState.isRecording)
    }

    private var liveRecordingSection: some View {
        let state = effectiveRecorderState
        return VStack(alignment: .leading, spacing: DS.Space.s4) {
            availabilityBannerIfNeeded(state)

            if let tooShortMessage, !tooShortMessage.isEmpty, !state.isRecording {
                DSInlineBanner(tooShortMessage, icon: .infoCircle3, style: .compact)
            }

            SprintActionRow(topPadding: DS.Space.s2) {
                if state.isRecording {
                    HStack(alignment: .center, spacing: DS.Space.s3) {
                        DSTextButton(
                            "取消",
                            muted: true,
                            flushRail: .leading,
                            tooltip: "取消本次录音",
                            action: onCancelRecording
                        )
                        .obsSkipAutoClick(true)
                        SpokenLiveRecordingMeterLeaf(
                            meterState: recorder.meterState,
                            previewOverride: previewRecordingOverride
                        )
                    }
                } else if state.canStartRecording {
                    let shortcut = WorkbenchPreferencesStore.shared.displayText(for: .holdToSpeak)
                    let keyLabel = shortcut == "Space" ? "空格" : shortcut
                    Text("点击或按\(keyLabel)开始录音")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .fixedSize()
                }
            } trailing: {
                recordTriggerButton(state: state)
            }
        }
    }

    private func draftReviewSection(_ draft: SpokenRecordingDraft) -> some View {
        let draftTrackKey = "speaking-draft:\(draft.id.uuidString)"
        let isPlayingDraft = audioController.isPlayingTrack(draftTrackKey)
        let isLoadingDraft = audioController.isLoadingTrack(draftTrackKey)
        let draftError = audioController.errorMessage(for: draftTrackKey)
        let saveButtonTitle = isSavingDraft
            ? "保存中…"
            : (isLastQueueItem ? "保存并完成" : "保存并下一题")

        return VStack(alignment: .leading, spacing: DS.Space.s4) {
            if let draftError, !draftError.isEmpty {
                DSInlineBanner(draftError, icon: .warning, style: .compact)
            }

            SprintActionRow(topPadding: DS.Space.s2) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    DSTextButton(
                        "重录",
                        icon: .rotateRight,
                        muted: true,
                        flushRail: .leading,
                        isDisabled: isSavingDraft,
                        tooltip: "放弃当前录音并重录",
                        action: onRerecordDraft
                    )
                    .obsSkipAutoClick(true)

                    SpokenDraftPlaybackButton(
                        wholeSecondState: audioController.relativeWholeSecondState,
                        durationSec: draft.durationSec,
                        isPlaying: isPlayingDraft,
                        isLoading: isLoadingDraft,
                        isDisabled: isSavingDraft,
                        action: onToggleDraftAudio
                    )
                }
            } trailing: {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    if isSavingDraft {
                        ProgressView().controlSize(.small)
                    }
                    DSPrimaryButton(
                        saveButtonTitle,
                        isDisabled: isSavingDraft,
                        tooltip: isLastQueueItem ? "保存录音并完成本轮录制" : "保存录音并进入下一题",
                        action: onSaveDraft
                    )
                    .obsSkipAutoClick(true)
                }
            }
        }
    }

    @ViewBuilder
    private func availabilityBannerIfNeeded(_ state: LocalAudioRecorderState) -> some View {
        switch state {
        case .microphonePermissionDenied:
            DSInlineBanner("需要麦克风权限才能录制口语回答。", icon: .warning, style: .compact) {
                DSTextButton("重新检测", muted: true) {
                    observabilityRecorder?.recordRecovery(
                        category: .permission, source: "local_audio_recorder", action: .retry,
                        operation: "refresh_mic_availability", code: "mic_denied",
                        message: "refresh_mic_availability",
                        extra: ["drill_id": "\(drill.id)"]
                    )
                    _ = recorder.refreshAvailability()
                }
                .obsControlId("verification.spoken.refresh_mic")
                .obsSkipAutoClick(true)
                DSTextButton("打开系统设置") {
                    observabilityRecorder?.recordRecovery(
                        category: .permission, source: "local_audio_recorder", action: .openSettings,
                        operation: "open_microphone_privacy_settings", code: "mic_denied",
                        message: "open_system_settings",
                        extra: ["drill_id": "\(drill.id)"]
                    )
                    recorder.openMicrophonePrivacySettings()
                }
                .obsControlId("verification.spoken.open_mic_settings")
                .obsSkipAutoClick(true)
            }
        case .error(let message):
            DSInlineBanner(message, icon: .warning, style: .compact) {
                DSTextButton("重新检测", muted: true) {
                    observabilityRecorder?.recordRecovery(
                        category: .audio, source: "local_audio_recorder", action: .retry,
                        operation: "refresh_audio_recorder_availability", code: "recorder_error",
                        message: message,
                        extra: ["drill_id": "\(drill.id)"]
                    )
                    _ = recorder.refreshAvailability()
                }
                .obsControlId("verification.spoken.refresh_mic")
                .obsSkipAutoClick(true)
            }
        case .idle, .requestingPermission, .ready, .recording:
            EmptyView()
        }
    }

    private func recordTriggerButton(state: LocalAudioRecorderState) -> some View {
        let isRecording = state.isRecording
        let isBusy = state == .requestingPermission
        let isDisabled = isBusy || state.isPermissionDenied
        let title: String = {
            switch state {
            case .recording:
                return isHoldingSpace ? "松开结束" : "结束录音"
            case .requestingPermission:
                return "请求权限中…"
            case .microphonePermissionDenied:
                return "麦克风不可用"
            case .idle, .ready, .error:
                return "开始录音"
            }
        }()
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)

        return DSPressableButton(scalesOnPress: !isDisabled, action: onToggleRecordingClick) { isPressed in
            let fg: Color = isRecording ? DS.Color.accent : (isDisabled ? DS.Color.inkSecondary : DS.Color.accentOnFill)
            let bg: Color = {
                if isRecording {
                    return isPressed ? DS.Color.fillPressed : DS.Color.accentTint
                }
                if isDisabled {
                    return DS.Color.fillHover
                }
                return DS.Color.accent
            }()
            let overlayFill: Color = {
                guard !isDisabled && !isRecording else { return .clear }
                if isPressed { return DS.Color.accentOverlayPressed }
                if isMicButtonHovered { return DS.Color.accentOverlayHover }
                return .clear
            }()

            HStack(alignment: .center, spacing: DS.Space.s2) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Reicon(.microphone2, size: .body, color: fg)
                }
                Text(title)
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(fg)
                    .lineLimit(1)
            }
            .padding(.horizontal, DS.Space.s4)
            .frame(height: DS.Space.primaryButtonHeight)
            .background(shape.fill(bg).overlay(shape.fill(overlayFill)))
            .overlay(
                shape.strokeBorder(isRecording ? DS.Color.accent : .clear, lineWidth: 1.5)
            )
            .contentShape(shape)
            .dsHoverOpacity(isDisabled: isDisabled, isHovered: isMicButtonHovered, reduceMotion: reduceMotion)
        }
        .obsSkipAutoClick(true)
        .dsInteractiveControl(
            isDisabled: isDisabled,
            isHovered: $isMicButtonHovered,
            label: title,
            tooltip: isRecording ? "结束本次录音" : "开始录音"
        )
    }

    @ViewBuilder
    private func shortAudioButton(
        isPlaying: Bool,
        isLoading: Bool,
        isDisabled: Bool,
        playTitle: String,
        pauseTitle: String,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: DS.Space.s1) {
            if isLoading {
                ProgressView().controlSize(.small)
            }
            DSTextButton(
                isPlaying ? pauseTitle : playTitle,
                icon: isPlaying ? .pause3 : .volumeHigh,
                muted: !isPlaying,
                flushRail: .trailing,
                isActive: isPlaying,
                isDisabled: isDisabled,
                tooltip: tooltip,
                action: action
            )
            .obsSkipAutoClick(true)
        }
    }

    static func formatRecordingClock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = max(0, min(Int(seconds.rounded(.down)), 359_999))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func formatDraftDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = max(1, min(Int(seconds.rounded()), 359_999))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct SpokenDraftPlaybackButton: View {
    @ObservedObject var wholeSecondState: AudioPlaybackWholeSecondState
    let durationSec: Double
    let isPlaying: Bool
    let isLoading: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        let total = SpokenDrillStageView.formatDraftDuration(durationSec)
        let title: String = {
            if isLoading { return "加载中…" }
            if isPlaying {
                let elapsed = SpokenDrillStageView.formatRecordingClock(Double(wholeSecondState.displayedSecond))
                return "暂停 \(elapsed) / \(total)"
            }
            return "试听 \(total)"
        }()
        DSTextButton(
            title,
            icon: isPlaying ? .pause3 : .play3,
            muted: !isPlaying,
            tabular: true,
            isActive: isPlaying,
            isDisabled: isDisabled || isLoading,
            tooltip: isPlaying ? "暂停试听" : "试听本次录音",
            action: action
        )
        .obsSkipAutoClick(true)
    }
}

private struct SpokenLiveRecordingMeterLeaf: View {
    @ObservedObject var meterState: LocalAudioRecorderMeterState
    let previewOverride: SpokenDrillStageView.PreviewRecordingOverride?

    var body: some View {
        let level = previewOverride?.level ?? meterState.inputLevel
        let elapsed = previewOverride?.elapsedSeconds ?? meterState.elapsedSeconds
        HStack(alignment: .center, spacing: DS.Space.s3) {
            SpokenInputLevelMeter(level: level)
            Text(SpokenDrillStageView.formatRecordingClock(elapsed))
                .font(DS.Font.bodyTabular)
                .foregroundStyle(DS.Color.accent)
                .fixedSize()
        }
    }
}

private struct SpokenInputLevelMeter: View {
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let weights: [Double] = [0.45, 0.78, 1.0, 0.78, 0.45]

    var body: some View {
        let clamped = level.isFinite ? min(1.0, max(0.0, level)) : 0.0
        HStack(alignment: .center, spacing: DS.Space.s1) {
            ForEach(Array(Self.weights.enumerated()), id: \.offset) { _, weight in
                let barHeight = max(4.0, (4.0 + clamped * 16.0 * weight).rounded())
                Capsule()
                    .fill(clamped > 0.04 ? DS.Color.accent : DS.Color.chartMuted)
                    .frame(width: 4, height: barHeight)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: clamped)
        .frame(height: DS.Font.lh20, alignment: .center)
        .accessibilityLabel("麦克风电平")
    }
}
