import IELTSData
import SwiftUI

struct QuestionReviewHeader: View {
    let item: QuestionItem
    let correctAnswer: String
    let isSelected: Bool
    let skill: Skill
    let audioTimestampSec: Double?
    let isAudioReady: Bool
    let shouldShowErrorPicker: Bool
    let controlsRevealed: Bool
    let clip: ClippableTextContext
    let onSelect: () -> Void
    let onPlayAudio: (() -> Void)?
    let onToggleGuessed: () -> Void
    let onUpdateErrorType: (String?) -> Void
    let onErrorMenuOpenChanged: (Bool) -> Void

    private var answerState: AnswerDiffView.State { !item.isCorrect ? .wrong : (item.isGuessed ? .guessed : .correct) }
    private var hasTrailingControls: Bool {
        (skill == .listening && audioTimestampSec != nil && onPlayAudio != nil) || item.isCorrect || shouldShowErrorPicker
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: DS.Space.s3) {
                qNumLabel
                answerDiff(singleLine: true)
                if hasTrailingControls {
                    trailingControlsCluster(compactOrder: false).frame(height: DS.Font.lh20).fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .leading)

            VStack(alignment: .leading, spacing: DS.Space.s2) {
                HStack(alignment: .top, spacing: DS.Space.s3) {
                    qNumLabel
                    answerDiff(singleLine: false)
                }
                .reviewLeadingFill()
                if hasTrailingControls { trailingControlsCluster(compactOrder: true).frame(height: DS.Font.lh20) }
            }
            .reviewLeadingFill()
        }
        .reviewLeadingFill()
    }

    private func answerDiff(singleLine: Bool) -> some View {
        AnswerDiffView(
            userAnswer: LegacyReviewRecovery.normalizeAnswerDisplay(item.userAnswer),
            correctAnswer: correctAnswer, state: answerState, isExpanded: isSelected,
            singleLine: singleLine, firstLineHeight: DS.Font.lh20, clip: clip, onTap: onSelect
        )
        .reviewLeadingFill().layoutPriority(1)
    }

    private var qNumLabel: some View {
        Text("Q\(item.qNum)")
            .font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.ink).lineLimit(1)
            .frame(width: DS.Space.qNumColumn, height: DS.Font.lh20, alignment: .leading).fixedSize()
    }

    private func trailingControlsCluster(compactOrder: Bool) -> some View {
        let errorTag: (DesktopMenuAlignment) -> ErrorTypeTag = {
            ErrorTypeTag(
                skill: skill, errorCode: item.effectiveErrorType, alignment: $0,
                onUpdateErrorType: onUpdateErrorType, onOpenChanged: onErrorMenuOpenChanged
            )
        }
        return HStack(alignment: .center, spacing: DS.Space.s4) {
            if compactOrder, shouldShowErrorPicker { errorTag(.leading) }
            if skill == .listening, let ts = audioTimestampSec, let onPlayAudio {
                InlineAudioTrigger(
                    label: .timestamp(ts), size: .compact, icon: .play3, isReady: isAudioReady,
                    isPlaying: false, help: "重播 R", action: onPlayAudio
                )
                .intentReveal(isVisible: controlsRevealed)
            }
            if item.isCorrect {
                let isGuessed = item.isGuessed
                let label = isGuessed ? "取消蒙对" : "标记为蒙对"
                DSIconButton(
                    .messageQuestion, label: label, tooltip: label,
                    layout: .compactSlot, isActive: isGuessed, action: onToggleGuessed
                )
                .intentReveal(isVisible: controlsRevealed || isGuessed)
            }
            if !compactOrder, shouldShowErrorPicker { errorTag(.trailing) }
        }
    }
}
