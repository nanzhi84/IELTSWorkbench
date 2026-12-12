import IELTSData
import SwiftUI

struct QuestionReviewHeader: View {
    let item: QuestionItem
    let correctAnswer: String
    let isSelected: Bool
    let audioTimestampSec: Double?
    let shouldShowErrorPicker: Bool
    let controlsRevealed: Bool
    let context: ObjectiveReviewColumnContext
    let onErrorMenuOpenChanged: (Bool) -> Void

    private var answerState: AnswerDiffView.State { !item.isCorrect ? .wrong : (item.isGuessed ? .guessed : .correct) }
    private var hasTrailingControls: Bool {
        (context.skill == .listening && audioTimestampSec != nil && context.onPlayAudio != nil)
            || item.isCorrect || shouldShowErrorPicker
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
            userAnswer: ObjectiveMaterialNormalizer.normalizeAnswerDisplay(item.userAnswer),
            correctAnswer: correctAnswer, state: answerState, isExpanded: isSelected,
            singleLine: singleLine, firstLineHeight: DS.Font.lh20, clip: context.clipContext,
            onTap: { context.onSelectQuestion(item) }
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
                skill: context.skill, errorCode: item.effectiveErrorType, alignment: $0,
                onUpdateErrorType: { context.onUpdateErrorType(item, $0) }, onOpenChanged: onErrorMenuOpenChanged
            )
        }
        return HStack(alignment: .center, spacing: DS.Space.s4) {
            if compactOrder, shouldShowErrorPicker { errorTag(.leading) }
            if context.skill == .listening, let ts = audioTimestampSec, let onPlayAudio = context.onPlayAudio {
                let replayShortcut = WorkbenchPreferencesStore.shared.displayText(for: .replayAudio)
                let replayHelp = context.isAudioReady ? "重播 \(replayShortcut)" : "本地音频未就绪"
                InlineAudioTrigger(
                    timestamp: ts, size: .compact, icon: .play3, isReady: context.isAudioReady,
                    isPlaying: false, help: replayHelp, action: { onPlayAudio(item) }
                )
                .intentReveal(isVisible: controlsRevealed)
            }
            if item.isCorrect {
                let isGuessed = item.isGuessed
                let label = isGuessed ? "取消蒙对" : "标记为蒙对"
                DSIconButton(
                    .messageQuestion, label: label, tooltip: label,
                    layout: .compactSlot, isActive: isGuessed, action: { context.onToggleGuessed(item) }
                )
                .intentReveal(isVisible: controlsRevealed || isGuessed)
            }
            if !compactOrder, shouldShowErrorPicker { errorTag(.trailing) }
        }
    }
}
