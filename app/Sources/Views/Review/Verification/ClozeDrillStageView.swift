import IELTSData
import SwiftUI

struct ClozeDrillStageView: View {
    let drill: PreparedReviewDrill
    let payload: ClozeDrillPayload
    @Binding var inputs: [Int: String]
    let evaluation: ClozeDrillEvaluation?
    let isRequeueRetry: Bool
    let isLastQueueItem: Bool
    let canSubmit: Bool
    @ObservedObject var audioController: DrillClipAudioController
    @FocusState.Binding var focusedBlankIndex: Int?
    let onSubmit: () -> Void
    let onAdvance: () -> Void
    let onReplayAudio: () -> Void

    private var orderedBlanks: [ClozeBlank] {
        payload.blanks.sorted { $0.index < $1.index }
    }

    private var isMultiBlank: Bool {
        orderedBlanks.count > 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            if isRequeueRetry {
                DSChip("本轮重测", tone: .muted, size: .compact)
            }

            stimulusSection

            clozeTemplateView

            if let evaluation {
                evaluationFeedbackSection(evaluation)
            } else {
                inputFieldsSection
                promptActionRow
            }
        }
        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
    }

    @ViewBuilder
    private var stimulusSection: some View {
        switch payload.stimulus.kind {
        case .audioClip:
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                ListeningDrillSliceAudioBar(
                    audioController: audioController,
                    trackKey: "listening-drill:\(drill.id)",
                    onReplay: onReplayAudio
                )
                if let instruction = payload.stimulus.instruction.dsNonEmpty {
                    Text(instruction)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        case .passageBlock:
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                if drill.readingPassageBlocks.isEmpty {
                    DSInlineBanner("未找到对应的阅读原文段落。", icon: .warning, style: .compact)
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.s4) {
                        ForEach(drill.readingPassageBlocks) { block in
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                if !block.label.isEmpty && block.label.count <= 12 {
                                    Text(block.label)
                                        .font(DS.Font.bodyStrong)
                                        .foregroundStyle(DS.Color.inkSecondary)
                                }
                                Text(block.text)
                                    .font(DS.Font.reading)
                                    .foregroundStyle(DS.Color.ink)
                                    .lineSpacing(DS.Font.lineSpacingReading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(DS.Space.s6)
                    .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                            .fill(DS.Color.surface)
                    )
                }

                let instruction = payload.stimulus.instruction.dsNonEmpty ?? "阅读上方段落，填入原文原词"
                Text(instruction)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .transferPrompt:
            let instruction = payload.stimulus.instruction.dsNonEmpty ?? "结合语义条件，在新语境中独立填入准确表达"
            HStack(alignment: .top, spacing: DS.Space.s2) {
                Reicon(.edit2, size: .inline, color: DS.Color.inkSecondary)
                    .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
                Text(instruction)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var clozeTemplateView: some View {
        Text(buildTemplateAttributedString())
            .lineSpacing(DS.Font.lineSpacingReading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private var inputFieldsSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            ForEach(orderedBlanks) { blank in
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    let cue = blank.cue.dsNonEmpty
                    if isMultiBlank || cue != nil {
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            if isMultiBlank {
                                let isFocused = focusedBlankIndex == blank.index
                                Text("空 \(blank.index)")
                                    .font(DS.Font.bodyStrongTabular)
                                    .foregroundStyle(isFocused ? DS.Color.accent : DS.Color.inkSecondary)
                                    .fixedSize()
                            }
                            if let cue {
                                Text(cue)
                                    .font(DS.Font.body)
                                    .foregroundStyle(DS.Color.inkSecondary)
                                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    DSInputField(
                        text: bindingForBlank(blank.index),
                        placeholder: isMultiBlank ? "输入第 \(blank.index) 空答案" : "输入答案",
                        size: isMultiBlank ? .regular : .large,
                        showsFocusRing: true,
                        onSubmit: onSubmit
                    )
                    .focused($focusedBlankIndex, equals: blank.index)
                }
            }
        }
    }

    private var promptActionRow: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            Spacer(minLength: 0)
            DSPrimaryButton("提交", isDisabled: !canSubmit, tooltip: "提交判分", action: onSubmit)
        }
        .padding(.top, DS.Space.s2)
    }

    private func evaluationFeedbackSection(_ eval: ClozeDrillEvaluation) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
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
            }

            VStack(alignment: .leading, spacing: DS.Space.s2) {
                ForEach(eval.blankResults) { result in
                    blankResultRow(result)
                }
            }
            .padding(DS.Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                    .fill(DS.Color.surface)
            )

            if let mistakeRef = payload.stimulus.sourceMistakeRef.dsNonEmpty {
                HStack(alignment: .top, spacing: DS.Space.s2) {
                    Reicon(.infoCircle3, size: .inline, color: DS.Color.inkSecondary)
                        .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
                    Text("原作文溯源：\(mistakeRef)")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.ink)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(DS.Space.s3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
                        .fill(DS.Color.fillHover)
                )
            }

            if let explanation = drill.record.explanation.dsNonEmpty {
                Text(explanation)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack(alignment: .center, spacing: DS.Space.s3) {
                if payload.stimulus.kind == .audioClip {
                    DSTextButton("重播切片", icon: .rotateRight, muted: true, flushRail: .leading, tooltip: "重播切片", action: onReplayAudio)
                }
                Spacer(minLength: DS.Space.s4)
                DSPrimaryButton(
                    (isLastQueueItem && eval.passed) ? "查看结算" : "下一题",
                    tooltip: "继续",
                    action: onAdvance
                )
            }
            .padding(.top, DS.Space.s2)
        }
    }

    private func blankResultRow(_ result: ClozeBlankEvaluation) -> some View {
        HStack(alignment: .top, spacing: DS.Space.s2) {
            Reicon(
                result.isCorrect ? .check : .xmark,
                size: .inline,
                color: result.isCorrect ? DS.Color.inkSecondary : DS.Color.ink
            )
            .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
            .fixedSize()

            if isMultiBlank {
                Text("\(result.index).")
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .fixedSize()
            }

            if result.isCorrect {
                let displayText = result.matchedAcceptedAnswer ?? result.expectedAnswer
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                    Text(displayText)
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.ink)
                        .textSelection(.enabled)
                    if result.matchedViaSpellingEquivalence {
                        Text("英美拼写等价")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                    }
                }
            } else if result.userInput.dsTrimmed.isEmpty {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text("未作答")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                    Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
                    Text(result.expectedAnswer)
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.accent)
                        .textSelection(.enabled)
                }
            } else {
                ReviewFlowLayout(horizontalSpacing: DS.Space.s2, verticalSpacing: DS.Space.s1) {
                    Text(buildDiffAttributedString(result.diffSegments))
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
                        Text(result.expectedAnswer)
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.accent)
                            .textSelection(.enabled)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func buildTemplateAttributedString() -> AttributedString {
        let baseAttrs = AttributeContainer([.font: DS.Font.reading, .foregroundColor: DS.Color.ink])
        let evalByIndex = evaluation.map { Dictionary(uniqueKeysWithValues: $0.blankResults.map { ($0.index, $0) }) } ?? [:]
        var combined = AttributedString()

        for segment in payload.templateSegments() {
            switch segment {
            case .text(let literal):
                combined += AttributedString(literal, attributes: baseAttrs)
            case .blank(let idx):
                if let blankEval = evalByIndex[idx] {
                    let answerText = blankEval.matchedAcceptedAnswer ?? blankEval.expectedAnswer
                    var token = AttributedString(answerText)
                    token.font = DS.Font.readingStrong
                    token.foregroundColor = DS.Color.accent
                    DS.TextMark.saved.apply(to: &token)
                    combined += token
                } else {
                    let typed = inputs[idx]?.dsTrimmed ?? ""
                    let isFocused = focusedBlankIndex == idx
                    if isMultiBlank {
                        var indexToken = AttributedString("\(idx) ")
                        indexToken.font = DS.Font.bodyStrongTabular
                        indexToken.foregroundColor = isFocused ? DS.Color.accent : DS.Color.inkSecondary
                        combined += indexToken
                    }
                    if !typed.isEmpty {
                        var answerToken = AttributedString(typed)
                        answerToken.font = DS.Font.readingStrong
                        answerToken.foregroundColor = isFocused ? DS.Color.accent : DS.Color.ink
                        DS.TextMark.saved.apply(to: &answerToken)
                        combined += answerToken
                    } else {
                        var blankToken = AttributedString("____")
                        blankToken.font = isFocused ? DS.Font.readingStrong : DS.Font.reading
                        blankToken.foregroundColor = isFocused ? DS.Color.accent : DS.Color.inkSecondary
                        combined += blankToken
                    }
                }
            }
        }
        return combined
    }

    private func buildDiffAttributedString(_ segments: [AnswerDiffSegment]) -> AttributedString {
        var result = AttributedString()
        for segment in segments where !segment.text.isEmpty {
            var part = AttributedString(segment.text)
            switch segment.kind {
            case .matched:
                part.font = DS.Font.bodyStrong
                part.foregroundColor = DS.Color.ink
            case .wrong, .extra:
                part.font = DS.Font.body
                DS.TextMark.deleted.apply(to: &part)
            case .missing:
                part.font = DS.Font.bodyStrong
                part.foregroundColor = DS.Color.accent
            }
            result += part
        }
        return result
    }

    private func bindingForBlank(_ index: Int) -> Binding<String> {
        Binding(
            get: { inputs[index] ?? "" },
            set: { inputs[index] = $0 }
        )
    }
}

private struct ListeningDrillSliceAudioBar: View {
    @ObservedObject var audioController: DrillClipAudioController
    let trackKey: String
    let onReplay: () -> Void

    @State private var isScrubbing = false
    @State private var scrubPreviewSeconds: Double = 0
    @State private var isTrackHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isActive = audioController.activeTrackKey == trackKey
        let isReady = isActive && audioController.isReady
        let isPlaying = isActive && audioController.isPlaying
        let isLoading = isActive && audioController.isLoading
        let errorMessage = isActive ? audioController.loadErrorMessage : nil
        let clipDuration = isActive ? audioController.clipDurationSec : 0
        let canInteract = isReady || isLoading

        VStack(alignment: .leading, spacing: DS.Space.s2) {
            if let errorMessage, !errorMessage.isEmpty, !canInteract {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Reicon(.volumeSlash, size: .body, color: DS.Color.inkSecondary)
                    Text(errorMessage)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(2)
                    Spacer(minLength: DS.Space.s2)
                    DSTextButton("重试", muted: true, flushRail: .trailing, action: onReplay)
                }
            } else {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    DSIconButton(
                        isPlaying ? .pause3 : .play3,
                        label: isPlaying ? "暂停切片音频" : "播放切片音频",
                        tooltip: isPlaying ? "暂停" : "播放",
                        layout: .flushSlot,
                        iconSize: .standard,
                        isAccented: canInteract,
                        isDisabled: !canInteract
                    ) {
                        if isActive { audioController.togglePlayPause() } else { onReplay() }
                    }

                    DSIconButton(
                        .rotateRight,
                        label: "重播切片",
                        tooltip: "重播切片",
                        layout: .compactSlot,
                        iconSize: .body,
                        isDisabled: !canInteract,
                        action: onReplay
                    )

                    SliceRelativeTimeLeaf(
                        wholeSecondState: audioController.relativeWholeSecondState,
                        duration: clipDuration,
                        isActive: isActive,
                        isScrubbing: isScrubbing,
                        scrubPreviewSeconds: scrubPreviewSeconds
                    )

                    if isLoading {
                        ProgressView().controlSize(.small)
                    }

                    Spacer(minLength: DS.Space.s2)

                    DesktopMenuIconButton(
                        .more,
                        label: "播放速度",
                        layout: .compactSlot,
                        iconSize: .body,
                        debugId: "drill-slice-speed-menu",
                        alignment: .trailing,
                        tooltip: "播放速度",
                        isDisabled: !canInteract
                    ) {
                        [
                            .submenu(
                                id: "drill-slice-speed",
                                title: "速度",
                                trailingText: AudioPlayerFormatting.formatRate(audioController.playbackRate),
                                children: DrillClipAudioController.supportedRates.map { rate in
                                    let label = AudioPlayerFormatting.formatRate(rate)
                                    return .item(
                                        id: "drill-speed-\(label)",
                                        title: label,
                                        isSelected: abs(audioController.playbackRate - rate) < 0.01
                                    ) {
                                        audioController.setPlaybackRate(rate)
                                    }
                                }
                            ),
                        ]
                    }
                }

                SliceProgressScrubber(
                    timeState: audioController.relativeTimeState,
                    duration: clipDuration,
                    isActive: isActive,
                    isScrubEnabled: isReady && clipDuration > 0,
                    isScrubbing: $isScrubbing,
                    scrubPreviewSeconds: $scrubPreviewSeconds,
                    isTrackHovered: $isTrackHovered,
                    reduceMotion: reduceMotion,
                    onScrubPreview: { audioController.scrubPreview(relativeSeconds: $0) },
                    onCommitScrub: { audioController.commitScrub(relativeSeconds: $0) },
                    onCancelScrub: { audioController.cancelScrub() }
                )
            }
        }
        .padding(.horizontal, DS.Space.s4)
        .padding(.vertical, DS.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                .fill(DS.Color.surface)
        )
    }
}

private struct SliceRelativeTimeLeaf: View {
    @ObservedObject var wholeSecondState: AudioPlaybackWholeSecondState
    let duration: Double
    let isActive: Bool
    let isScrubbing: Bool
    let scrubPreviewSeconds: Double

    var body: some View {
        let elapsed = isScrubbing
            ? AudioPlayerFormatting.formatTime(scrubPreviewSeconds)
            : (isActive ? AudioPlayerFormatting.formatWholeSeconds(wholeSecondState.displayedSecond) : "00:00")
        HStack(spacing: DS.Space.s1) {
            Text(elapsed).foregroundStyle(DS.Color.ink)
            Text("/").foregroundStyle(DS.Color.inkSecondary)
            Text(AudioPlayerFormatting.formatTime(duration)).foregroundStyle(DS.Color.inkSecondary)
        }
        .font(DS.Font.bodyTabular)
        .fixedSize()
    }
}

private struct SliceProgressScrubber: View {
    @ObservedObject var timeState: AudioPlaybackTimeState
    let duration: Double
    let isActive: Bool
    let isScrubEnabled: Bool
    @Binding var isScrubbing: Bool
    @Binding var scrubPreviewSeconds: Double
    @Binding var isTrackHovered: Bool
    let reduceMotion: Bool
    let onScrubPreview: (Double) -> Void
    let onCommitScrub: (Double) -> Void
    let onCancelScrub: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width.isFinite ? max(1, proxy.size.width) : 1
            let dur = duration.isFinite && duration > 0 ? duration : 0
            let current = isScrubbing ? scrubPreviewSeconds : (isActive ? timeState.currentTime : 0)
            let progressX = dur > 0 ? w * min(max(current / dur, 0), 1) : 0
            let showKnob = isScrubEnabled && (isTrackHovered || isScrubbing)

            ZStack(alignment: .leading) {
                Capsule().fill(DS.Color.hairline).frame(height: 4)
                Capsule()
                    .fill(isScrubEnabled ? DS.Color.accent : DS.Color.chartMuted)
                    .frame(width: progressX, height: 4)
                    .allowsHitTesting(false)
                Circle()
                    .fill(DS.Color.accent)
                    .frame(width: 12, height: 12)
                    .opacity(showKnob ? 1 : 0)
                    .offset(x: max(0, min(w - 12, progressX - 6)))
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: showKnob)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isScrubEnabled, dur > 0, value.location.x.isFinite else { return }
                        isScrubbing = true
                        let preview = min(max(value.location.x / w, 0), 1) * dur
                        scrubPreviewSeconds = preview
                        onScrubPreview(preview)
                    }
                    .onEnded { value in
                        isScrubbing = false
                        guard isScrubEnabled, dur > 0, value.location.x.isFinite else {
                            onCancelScrub()
                            return
                        }
                        onCommitScrub(min(max(value.location.x / w, 0), 1) * dur)
                    }
            )
            .dsTrackHover($isTrackHovered)
        }
        .frame(height: 20)
    }
}
