import IELTSData
import SwiftUI

struct ClozeDrillStageView: View {
    let drill: PreparedReviewDrill
    let payload: ClozeDrillPayload
    let clozeInputStore: ClozeDraftInputStore
    let evaluation: ClozeDrillEvaluation?
    let isRequeueRetry: Bool
    let isLastQueueItem: Bool
    let audioController: DrillClipAudioController
    @FocusState.Binding var focusedBlankIndex: Int?
    var simulatedFocusedBlankIndex: Int? = nil
    let onSubmit: () -> Void
    let onAdvance: () -> Void
    let onReplayAudio: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var orderedBlanks: [ClozeBlank] { drill.orderedClozeBlanks }

    private var isMultiBlank: Bool { orderedBlanks.count > 1 }

    private var stimulusToTaskSpacing: CGFloat {
        switch payload.stimulus.kind {
        case .audioClip:
            return DS.Space.s6
        case .passageBlock:
            return DS.Space.s9
        case .transferPrompt:
            return 0
        }
    }

    private var taskInstruction: String? {
        switch payload.stimulus.kind {
        case .audioClip:
            return payload.stimulus.instruction.dsNonEmpty
        case .passageBlock:
            return payload.stimulus.instruction.dsNonEmpty ?? "阅读上方段落，填入原文原词"
        case .transferPrompt:
            return payload.stimulus.instruction.dsNonEmpty ?? "结合语义条件，在新语境中独立填入准确表达"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isRequeueRetry {
                VerificationRetryBadge()
                    .padding(.bottom, DS.Space.s4)
            }

            stimulusSection

            clozeTaskSection
                .padding(.top, stimulusToTaskSpacing)

            Group {
                if let evaluation {
                    evaluationFeedbackSection(evaluation)
                        .padding(.top, DS.Space.s6)
                        .transition(.opacity)
                } else {
                    promptActionRow
                        .padding(.top, DS.Space.s6)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: evaluation != nil)
        }
        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
        .obsScreen("review.cloze_drill")
        .obsEntityContext(["drill_id": "\(drill.id)", "skill": drill.record.skill.rawValue])
    }

    @ViewBuilder
    private var stimulusSection: some View {
        switch payload.stimulus.kind {
        case .audioClip:
            ClozeAudioStimulusView(
                drillId: drill.id,
                audioController: audioController,
                onReplayAudio: onReplayAudio
            )

        case .passageBlock:
            ClozePassageStimulusView(blocks: drill.readingPassageBlocks)
                .equatable()

        case .transferPrompt:
            EmptyView()
        }
    }

    private var clozeTaskSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            if let instruction = taskInstruction {
                Text(instruction)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ClozeEditorInputLeaf(
                payload: payload,
                orderedBlanks: drill.orderedClozeBlanks,
                pretokenizedTokens: drill.pretokenizedClozeTokens,
                clozeInputStore: clozeInputStore,
                evaluation: evaluation,
                focusedBlankIndex: $focusedBlankIndex,
                simulatedFocusedBlankIndex: simulatedFocusedBlankIndex
            )
        }
    }

    private var promptActionRow: some View {
        ClozeSubmitActionLeaf(
            orderedBlanks: drill.orderedClozeBlanks,
            clozeInputStore: clozeInputStore,
            onSubmit: onSubmit
        )
    }

    private func evaluationFeedbackSection(_ eval: ClozeDrillEvaluation) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            VerificationEvaluationBanner(passed: eval.passed)

            VStack(alignment: .leading, spacing: DS.Space.s2) {
                ForEach(eval.blankResults) { result in
                    blankResultRow(result)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let explanation = drill.record.explanation.dsNonEmpty {
                Text(explanation)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            SprintActionRow(topPadding: DS.Space.s2) {
                if payload.stimulus.kind == .audioClip {
                    DSTextButton("重播切片", icon: .rotateRight, muted: true, flushRail: .leading, tooltip: "重播切片", action: onReplayAudio)
                        .obsControlId("cloze_drill_replay_audio")
                }
            } trailing: {
                DSPrimaryButton(
                    (isLastQueueItem && eval.passed) ? "查看结算" : "下一题",
                    tooltip: "继续",
                    action: onAdvance
                )
                .obsControlId((isLastQueueItem && eval.passed) ? "cloze_drill_view_summary" : "cloze_drill_next")
            }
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
                Text("\(result.index)")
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

}

private struct ClozePassageStimulusView: View, Equatable {
    let blocks: [ReviewVerificationPassageBlock]

    var body: some View {
        if blocks.isEmpty {
            DSInlineBanner("未找到对应的阅读原文段落。", icon: .warning, style: .compact)
        } else {
            VStack(alignment: .leading, spacing: DS.Space.s4) {
                ForEach(blocks) { block in
                    VerificationLabeledSection((!block.label.isEmpty && block.label.count <= 12) ? block.label : nil) {
                        Text(block.text)
                            .font(DS.Font.reading)
                            .foregroundStyle(DS.Color.ink)
                            .lineSpacing(DS.Font.lineSpacingReading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
        }
    }
}

private struct ClozeAudioStimulusView: View {
    let drillId: Int64
    @ObservedObject var audioController: DrillClipAudioController
    let onReplayAudio: () -> Void

    var body: some View {
        let trackKey = "listening-drill:\(drillId)"
        let isActive = audioController.activeTrackKey == trackKey
        let isReady = isActive && audioController.isReady
        let isPlaying = isActive && audioController.isPlaying
        let isLoading = isActive && audioController.isLoading
        let errorMessage = isActive ? audioController.loadErrorMessage : nil
        let clipDuration = isActive ? audioController.clipDurationSec : 0
        let canInteract = isReady || isLoading

        AudioPlayerBar(
            timeState: audioController.relativeTimeState,
            wholeSecondState: audioController.relativeWholeSecondState,
            isActiveTrack: isActive,
            isPlaying: isPlaying,
            isLoading: isLoading,
            isPlayEnabled: canInteract,
            isScrubEnabled: isReady && clipDuration > 0,
            isSkipEnabled: isReady && clipDuration > 0,
            isSpeedMenuEnabled: canInteract,
            isTimeHighlighted: isReady,
            duration: clipDuration,
            playbackRate: audioController.playbackRate,
            supportedRates: DrillClipAudioController.supportedRates,
            errorMessage: errorMessage,
            secondaryControls: .persistent,
            accessibilityLabel: "听力切片音频",
            playLabel: "播放切片音频",
            pauseLabel: "暂停切片音频",
            playTooltip: "播放",
            pauseTooltip: "暂停",
            speedMenuDebugId: "drill-slice-speed-menu",
            onTogglePlayPause: {
                if isActive { audioController.togglePlayPause() } else { onReplayAudio() }
            },
            onSkip: { audioController.skip(by: $0) },
            onSelectPlaybackRate: { audioController.setPlaybackRate($0) },
            onScrubPreview: { audioController.scrubPreview(relativeSeconds: $0) },
            onCommitScrub: { audioController.commitScrub(relativeSeconds: $0) },
            onCancelScrub: { audioController.cancelScrub() },
            onRetry: onReplayAudio
        ) { EmptyView() }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ClozeEditorInputLeaf: View {
    let payload: ClozeDrillPayload
    let orderedBlanks: [ClozeBlank]
    let pretokenizedTokens: [InlineClozeToken]
    @ObservedObject var clozeInputStore: ClozeDraftInputStore
    let evaluation: ClozeDrillEvaluation?
    @FocusState.Binding var focusedBlankIndex: Int?
    let simulatedFocusedBlankIndex: Int?

    var body: some View {
        InlineClozeEditorView(
            payload: payload,
            inputs: $clozeInputStore.inputs,
            evaluation: evaluation,
            focusedBlankIndex: $focusedBlankIndex,
            simulatedFocusedBlankIndex: simulatedFocusedBlankIndex,
            orderedBlanks: orderedBlanks,
            pretokenizedTokens: pretokenizedTokens
        )
    }
}

private struct ClozeSubmitActionLeaf: View {
    let orderedBlanks: [ClozeBlank]
    @ObservedObject var clozeInputStore: ClozeDraftInputStore
    let onSubmit: () -> Void

    var body: some View {
        SprintActionRow(topPadding: DS.Space.s2) {
            DSPrimaryButton(
                "提交",
                isDisabled: !clozeInputStore.hasAnyInput(for: orderedBlanks),
                tooltip: "提交判分",
                action: onSubmit
            )
            .obsControlId("cloze_drill_submit")
        }
    }
}
