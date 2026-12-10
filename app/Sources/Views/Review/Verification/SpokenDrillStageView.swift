import IELTSData
import SwiftUI

struct SpokenDrillStageView: View {
    let drill: PreparedReviewDrill
    let payload: SpokenShortAnswerPayload
    let evaluation: SpokenShortAnswerEvaluation?
    let isRequeueRetry: Bool
    let isLastQueueItem: Bool
    let isHoldingSpace: Bool
    let noSpeechMessage: String?
    @ObservedObject var recognizer: LocalOfflineSpeechRecognizer
    @ObservedObject var audioController: DrillClipAudioController
    let onToggleQuestionAudio: () -> Void
    let onToggleModelAudio: () -> Void
    let onToggleRecordingClick: () -> Void
    let onCancelRecording: () -> Void
    let onAdvance: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMicButtonHovered = false

    private var questionTrackKey: String { "speaking-question:\(drill.id)" }
    private var modelTrackKey: String { "speaking-model:\(drill.id)" }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            if isRequeueRetry {
                DSChip("本轮重测", tone: .muted, size: .compact)
            }

            examinerPromptSection

            criteriaChecklistSection

            if let evaluation {
                evaluationSection(evaluation)
            } else {
                recordingSection
            }
        }
        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
    }

    private var examinerPromptSection: some View {
        let isPlayingQuestion = audioController.isPlayingTrack(questionTrackKey)
        let isLoadingQuestion = audioController.isLoadingTrack(questionTrackKey)
        let questionError = audioController.errorMessage(for: questionTrackKey)

        return VStack(alignment: .leading, spacing: DS.Space.s3) {
            if !drill.examinerQuestion.isEmpty || drill.questionAudioURL != nil {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        DSChip("Part \(drill.speakingTurnPart)", tone: .muted, size: .compact)
                        Spacer(minLength: DS.Space.s2)
                        if drill.questionAudioURL != nil {
                            if isLoadingQuestion {
                                ProgressView().controlSize(.small)
                            }
                            DSTextButton(
                                isPlayingQuestion ? "暂停考官原音" : "重播考官问题",
                                icon: isPlayingQuestion ? .pause3 : .volumeHigh,
                                muted: !isPlayingQuestion,
                                flushRail: .trailing,
                                tooltip: "重播考官问题 R",
                                action: onToggleQuestionAudio
                            )
                        }
                    }

                    if !drill.examinerQuestion.isEmpty {
                        Text(drill.examinerQuestion)
                            .font(DS.Font.reading)
                            .foregroundStyle(DS.Color.ink)
                            .lineSpacing(DS.Font.lineSpacingReading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                    if let questionError, !questionError.isEmpty {
                        Text(questionError)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                    }
                }
                .padding(DS.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                        .fill(DS.Color.surface)
                )
            }

            VStack(alignment: .leading, spacing: DS.Space.s1) {
                Text("回答意图")
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.inkSecondary)
                Text(payload.intentZh)
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
                    .lineSpacing(DS.Font.lineSpacingReading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var criteriaChecklistSection: some View {
        let matchedIndexSet: Set<Int> = Set(
            evaluation?.groupResults.filter(\.isMatched).map(\.groupIndex) ?? []
        )

        return VStack(alignment: .leading, spacing: DS.Space.s3) {
            HStack(alignment: .top, spacing: DS.Space.s3) {
                Text("必用表达")
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .frame(width: DS.Space.s16, alignment: .leading)
                    .padding(.top, DS.Space.s1)

                ReviewFlowLayout(horizontalSpacing: DS.Space.s2, verticalSpacing: DS.Space.s2) {
                    ForEach(Array(payload.requiredGroups.enumerated()), id: \.offset) { idx, group in
                        let primaryPhrase = group.acceptedPhrases.first ?? ""
                        let chipTitle = primaryPhrase.isEmpty ? group.label : "\(primaryPhrase) · \(group.label)"
                        let isMatched = matchedIndexSet.contains(idx)
                        let tone: DSChip.Tone = (evaluation != nil && isMatched) ? .accent : .neutral
                        let tooltip = group.acceptedPhrases.count > 1
                            ? "可接受表达：\(group.acceptedPhrases.joined(separator: " / "))"
                            : group.label
                        DSChip(chipTitle, tone: tone)
                            .dsOptionalHelp(tooltip)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }

            if !payload.forbiddenPatterns.isEmpty {
                HStack(alignment: .top, spacing: DS.Space.s3) {
                    Text("避开旧错")
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .frame(width: DS.Space.s16, alignment: .leading)
                        .padding(.top, DS.Space.s1)

                    ReviewFlowLayout(horizontalSpacing: DS.Space.s2, verticalSpacing: DS.Space.s2) {
                        ForEach(Array(payload.forbiddenPatterns.enumerated()), id: \.offset) { _, item in
                            Text(item.pattern)
                                .font(DS.Font.body)
                                .textMark(.deleted)
                                .padding(.horizontal, DS.Space.s2)
                                .frame(height: DS.Space.s6)
                                .background(
                                    RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
                                        .fill(DS.Color.fillHover)
                                )
                                .dsOptionalHelp(item.reason.dsNonEmpty)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var recordingSection: some View {
        let state = recognizer.state
        let liveText = recognizer.partialTranscript.dsTrimmed
        let liveWordCount = LocalOfflineSpeechRecognizer.countWords(in: liveText)

        return VStack(alignment: .leading, spacing: DS.Space.s4) {
            availabilityBannerIfNeeded(state)

            if let noSpeechMessage, !noSpeechMessage.isEmpty, !state.isActive {
                DSInlineBanner(noSpeechMessage, icon: .infoCircle3, style: .compact)
            }

            if state.isActive || !liveText.isEmpty {
                VStack(alignment: .leading, spacing: DS.Space.s3) {
                    if liveText.isEmpty {
                        Text(state.isFinalizing ? "正在落定离线转写…" : "正在聆听，请自然说出完整短答…")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                    } else {
                        Text(liveText)
                            .font(DS.Font.reading)
                            .foregroundStyle(DS.Color.ink)
                            .lineSpacing(DS.Font.lineSpacingReading)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(alignment: .center, spacing: DS.Space.s3) {
                        if state.isRecording {
                            SpokenInputLevelMeter(level: recognizer.inputLevel)
                        } else if state.isFinalizing {
                            ProgressView().controlSize(.small)
                        }
                        Spacer(minLength: DS.Space.s2)
                        Text("\(liveWordCount) / \(payload.minWordCount) 词")
                            .font(DS.Font.bodyTabular)
                            .foregroundStyle(liveWordCount >= payload.minWordCount ? DS.Color.accent : DS.Color.inkSecondary)
                    }
                }
                .padding(DS.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                        .fill(DS.Color.surface)
                )
            }

            HStack(alignment: .center, spacing: DS.Space.s3) {
                recordTriggerButton(state: state)

                if state.isRecording {
                    DSTextButton("取消", muted: true, tooltip: "取消本次录音 Esc", action: onCancelRecording)
                } else if state.canStartRecording {
                    Text("按住 Space 开口说，松开自动判分（最少 \(payload.minWordCount) 词）")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(.top, DS.Space.s2)
        }
    }

    @ViewBuilder
    private func availabilityBannerIfNeeded(_ state: LocalSpeechAvailabilityState) -> some View {
        switch state {
        case .microphonePermissionDenied:
            DSInlineBanner("需要麦克风权限才能进行离线口语验收。", icon: .warning, style: .compact) {
                DSTextButton("重新检测", muted: true) { _ = recognizer.refreshAvailability() }
                DSTextButton("打开系统设置") { recognizer.openMicrophonePrivacySettings() }
            }
        case .speechPermissionDenied:
            DSInlineBanner("需要语音识别权限才能启用本地离线转写。", icon: .warning, style: .compact) {
                DSTextButton("重新检测", muted: true) { _ = recognizer.refreshAvailability() }
                DSTextButton("打开系统设置") { recognizer.openSpeechRecognitionPrivacySettings() }
            }
        case .onDeviceUnavailable:
            DSInlineBanner("当前设备暂不支持 en-US 本地离线语音识别（已禁止云端回退）。", icon: .warning, style: .compact) {
                DSTextButton("重新检测", muted: true) { _ = recognizer.refreshAvailability() }
            }
        case .error(let message):
            DSInlineBanner(message, icon: .warning, style: .compact)
        case .idle, .requestingPermission, .ready, .recording, .finalizing:
            EmptyView()
        }
    }

    private func recordTriggerButton(state: LocalSpeechAvailabilityState) -> some View {
        let isRecording = state.isRecording
        let isBusy = state.isFinalizing || state == .requestingPermission
        let isDisabled = isBusy || state.isPermissionDenied || state == .onDeviceUnavailable
        let title: String = {
            switch state {
            case .recording:
                return isHoldingSpace ? "松开 Space 结束" : "结束录音并判分"
            case .finalizing:
                return "正在判分…"
            case .requestingPermission:
                return "请求权限中…"
            case .speechPermissionDenied, .microphonePermissionDenied, .onDeviceUnavailable:
                return "离线识别不可用"
            case .idle, .ready, .error:
                return "点击开始说话"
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
        .dsInteractiveControl(
            isDisabled: isDisabled,
            isHovered: $isMicButtonHovered,
            label: title,
            tooltip: isRecording ? "结束录音并自动判分" : "按住 Space 或点击开始离线录音"
        )
    }

    private func evaluationSection(_ eval: SpokenShortAnswerEvaluation) -> some View {
        let isPlayingModel = audioController.isPlayingTrack(modelTrackKey)
        let isLoadingModel = audioController.isLoadingTrack(modelTrackKey)
        let modelError = audioController.errorMessage(for: modelTrackKey)

        return VStack(alignment: .leading, spacing: DS.Space.s4) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Reicon(
                    eval.passed ? .tickCircle : .xmark,
                    size: .body,
                    color: eval.passed ? DS.Color.accent : DS.Color.ink
                )
                Text(eval.passed ? "通过" : "未通过")
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(eval.passed ? DS.Color.accent : DS.Color.ink)
                if !eval.passed {
                    Text("已排至本轮队尾，稍后重测")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
                Spacer(minLength: DS.Space.s2)
                Text("\(eval.wordCount) / \(eval.minWordCount) 词")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(eval.meetsMinWordCount ? DS.Color.inkSecondary : DS.Color.ink)
            }

            VStack(alignment: .leading, spacing: DS.Space.s2) {
                Text("离线识别结果")
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.inkSecondary)
                Text(buildHighlightedTranscript(eval))
                    .lineSpacing(DS.Font.lineSpacingReading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(DS.Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                    .fill(DS.Color.surface)
            )

            if !eval.passed {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    if !eval.meetsMinWordCount {
                        diagnosticLine("有效词数不足：当前 \(eval.wordCount) 词，至少需要 \(eval.minWordCount) 词。")
                    }
                    ForEach(Array(eval.missingRequiredGroups.enumerated()), id: \.offset) { _, missing in
                        let examples = missing.acceptedPhrases.prefix(3).joined(separator: " / ")
                        diagnosticLine("未命中「\(missing.label)」：可使用 \(examples)")
                    }
                    ForEach(Array(eval.forbiddenHits.enumerated()), id: \.offset) { _, hit in
                        let reasonSuffix = hit.reason.isEmpty ? "" : "（\(hit.reason)）"
                        diagnosticLine("触发旧错「\(hit.pattern)」\(reasonSuffix)")
                    }
                }
            }

            if let explanation = drill.record.explanation.dsNonEmpty {
                Text(explanation)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !eval.passed {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        Text("参考示范")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                        Spacer(minLength: DS.Space.s2)
                        if drill.modelAnswerAudioURL != nil {
                            if isLoadingModel {
                                ProgressView().controlSize(.small)
                            }
                            DSTextButton(
                                isPlayingModel ? "暂停示范" : "试听示范",
                                icon: isPlayingModel ? .pause3 : .volumeHigh,
                                muted: !isPlayingModel,
                                flushRail: .trailing,
                                tooltip: "试听示范发音",
                                action: onToggleModelAudio
                            )
                        }
                    }

                    Text(payload.referenceAnswer)
                        .font(DS.Font.reading)
                        .foregroundStyle(DS.Color.ink)
                        .lineSpacing(DS.Font.lineSpacingReading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    if let modelError, !modelError.isEmpty {
                        Text(modelError)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                    }
                }
                .padding(DS.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                        .fill(DS.Color.surface)
                )
            }

            HStack(alignment: .center, spacing: DS.Space.s3) {
                Spacer(minLength: DS.Space.s4)
                DSPrimaryButton(
                    (isLastQueueItem && eval.passed) ? "查看结算" : "下一题",
                    tooltip: "继续 Enter",
                    action: onAdvance
                )
            }
            .padding(.top, DS.Space.s2)
        }
    }

    private func diagnosticLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: DS.Space.s2) {
            Reicon(.warning, size: .inline, color: DS.Color.inkSecondary)
                .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
                .fixedSize()
            Text(text)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.ink)
                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func buildHighlightedTranscript(_ eval: SpokenShortAnswerEvaluation) -> AttributedString {
        guard !eval.highlightSegments.isEmpty else {
            return AttributedString(
                eval.transcript,
                attributes: AttributeContainer([.font: DS.Font.reading, .foregroundColor: DS.Color.ink])
            )
        }
        var result = AttributedString()
        for segment in eval.highlightSegments where !segment.text.isEmpty {
            var part = AttributedString(segment.text)
            switch segment.kind {
            case .plain:
                part.font = DS.Font.reading
                part.foregroundColor = DS.Color.ink
            case .requiredMatched:
                part.font = DS.Font.readingStrong
                part.foregroundColor = DS.Color.accent
                part.backgroundColor = DS.Color.accentTint
            case .forbiddenHit:
                part.font = DS.Font.reading
                DS.TextMark.deleted.apply(to: &part)
                part.backgroundColor = DS.Color.fillSelected
            }
            result += part
        }
        return result
    }
}

private struct SpokenInputLevelMeter: View {
    let level: Double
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
        .frame(height: DS.Font.lh20, alignment: .center)
        .accessibilityLabel("麦克风电平")
    }
}
