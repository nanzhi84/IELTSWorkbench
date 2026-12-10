import IELTSData
import SwiftUI

public struct QuestionReviewHeader: View {
    public let qNum: Int
    public let isCorrect: Bool
    public let isGuessed: Bool
    public let userAnswer: String
    public let correctAnswer: String
    public let isSelected: Bool
    public let skill: Skill
    public let audioTimestampSec: Double?
    public let isAudioReady: Bool
    public let shouldShowErrorPicker: Bool
    public let errorCode: String
    public let controlsRevealed: Bool
    public let clip: ClippableTextContext?
    public let onSelect: () -> Void
    public let onPlayAudio: (() -> Void)?
    public let onToggleGuessed: () -> Void
    public let onUpdateErrorType: (String?) -> Void
    public let onErrorMenuOpenChanged: (Bool) -> Void

    private var answerState: AnswerDiffView.State { !isCorrect ? .wrong : (isGuessed ? .guessed : .correct) }
    private var hasSecondaryControls: Bool { (skill == .listening && audioTimestampSec != nil && onPlayAudio != nil) || isCorrect }
    private var hasTrailingControls: Bool { hasSecondaryControls || shouldShowErrorPicker }

    public var body: some View {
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
            userAnswer: userAnswer, correctAnswer: correctAnswer, state: answerState, isExpanded: isSelected,
            singleLine: singleLine, firstLineHeight: DS.Font.lh20, clip: clip, onTap: onSelect
        )
        .reviewLeadingFill().layoutPriority(1)
    }

    private var qNumLabel: some View {
        Text("Q\(qNum)")
            .font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.ink).lineLimit(1)
            .frame(width: DS.Space.qNumColumn, height: DS.Font.lh20, alignment: .leading).fixedSize()
    }

    private func trailingControlsCluster(compactOrder: Bool) -> some View {
        let errorTag: (DesktopMenuAlignment) -> ErrorTypeTag = {
            ErrorTypeTag(
                skill: skill, errorCode: errorCode, alignment: $0,
                onUpdateErrorType: onUpdateErrorType, onOpenChanged: onErrorMenuOpenChanged
            )
        }
        return HStack(alignment: .center, spacing: DS.Space.s4) {
            if compactOrder, shouldShowErrorPicker { errorTag(.leading) }
            if hasSecondaryControls {
                HStack(alignment: .center, spacing: DS.Space.s4) {
                    if skill == .listening, let ts = audioTimestampSec, let onPlayAudio {
                        InlineAudioTrigger(
                            label: .timestamp(ts), size: .compact, icon: .play3, isReady: isAudioReady,
                            isPlaying: false, help: "重播 R", action: onPlayAudio
                        )
                        .intentReveal(isVisible: controlsRevealed)
                    }
                    if isCorrect {
                        let label = isGuessed ? "取消蒙对" : "标记为蒙对"
                        DSIconButton(
                            .messageQuestion, label: label, tooltip: label,
                            layout: .compactSlot, isActive: isGuessed, action: onToggleGuessed
                        )
                        .intentReveal(isVisible: controlsRevealed || isGuessed)
                    }
                }
            }
            if !compactOrder, shouldShowErrorPicker { errorTag(.trailing) }
        }
    }
}
