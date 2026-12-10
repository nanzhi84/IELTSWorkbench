import AppKit
import IELTSData
import SwiftUI

public struct QuestionReviewCard: View {
    public let item: QuestionItem
    public let skill: Skill
    public let paraphraseSourceHeader: String
    public var isSelected = false
    public var predecodedAnchor: EvidenceAnchor? = nil
    public var audioTimestampSec: Double? = nil
    public var isAudioReady = false
    public var focusCoordinator: ScrollReadingFocusCoordinator? = nil
    public var scrollSpaceName = "reviewQuestionsViewport"
    public var viewportHeight: CGFloat = 0
    public var contentWidth: CGFloat = 0
    public var clipContext: ReviewQuestionClipContext? = nil
    public let onSelect: () -> Void
    public let onToggleGuessed: () -> Void
    public let onUpdateErrorType: (String?) -> Void
    public var onPlayAudio: (() -> Void)? = nil
    public var onTapParaphrase: ((String) -> Void)? = nil
    public var onQuickClipParaphrase: ((ParaphrasePair) -> Void)? = nil

    func hasSameRowContent(as other: QuestionReviewCard) -> Bool {
        item == other.item && skill == other.skill && paraphraseSourceHeader == other.paraphraseSourceHeader
            && isSelected == other.isSelected && predecodedAnchor == other.predecodedAnchor
            && audioTimestampSec == other.audioTimestampSec && isAudioReady == other.isAudioReady
            && contentWidth == other.contentWidth && (onPlayAudio != nil) == (other.onPlayAudio != nil)
            && (onTapParaphrase != nil) == (other.onTapParaphrase != nil)
            && (onQuickClipParaphrase != nil) == (other.onQuickClipParaphrase != nil)
            && ReviewClipEquality.equal(clipContext, other.clipContext)
    }

    public var body: some View {
        if let focusCoordinator {
            ObservedFocusQuestionRow(coordinator: focusCoordinator, card: self)
        } else {
            QuestionReviewRowBody(card: self, focusCoordinator: nil, coordinatorRevealed: nil).equatable()
        }
    }
}

private struct ObservedFocusQuestionRow: View {
    @ObservedObject var coordinator: ScrollReadingFocusCoordinator
    let card: QuestionReviewCard

    var body: some View {
        let rowKey = AnyHashable(card.item.id)
        QuestionReviewRowBody(
            card: card, focusCoordinator: coordinator,
            coordinatorRevealed: coordinator.shouldRevealControls(for: rowKey, isSelected: card.isSelected)
        )
        .equatable()
        .background(
            ReviewScrollFocusRowReporter(
                rowId: rowKey, coordinateSpaceName: card.scrollSpaceName,
                viewportHeight: card.viewportHeight, coordinator: coordinator
            )
        )
    }
}

private struct QuestionReviewRowBody: View, Equatable {
    let card: QuestionReviewCard
    let focusCoordinator: ScrollReadingFocusCoordinator?
    let coordinatorRevealed: Bool?

    static func == (lhs: QuestionReviewRowBody, rhs: QuestionReviewRowBody) -> Bool {
        lhs.card.hasSameRowContent(as: rhs.card)
            && lhs.focusCoordinator === rhs.focusCoordinator
            && lhs.coordinatorRevealed == rhs.coordinatorRevealed
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isErrorMenuOpen = false

    private var item: QuestionItem { card.item }
    private var trimmedDiagnosis: String { item.agyDiagnosis.trimmedReviewText }

    private var shouldShowErrorPicker: Bool {
        if !item.isCorrect { return true }
        let code = item.effectiveErrorType
        return !code.isEmpty && !(item.isGuessed && code == ListeningErrorType.guessedLucky.rawValue)
    }

    var body: some View {
        let anchor = card.predecodedAnchor ?? item.decodedEvidenceAnchor
        let pairs = (anchor?.paraphrasePairs ?? []).filter {
            !$0.question.trimmedReviewText.isEmpty && !$0.source.trimmedReviewText.isEmpty
        }
        let hasProse = !trimmedDiagnosis.isEmpty
        let sourceUnitTitle = card.paraphraseSourceHeader.contains("原音") ? "原音表达" : "原文表达"
        let normalizedCorrect = LegacyReviewRecovery.normalizeAnswerDisplay(item.correctAnswer).nonEmptyReview ?? item.correctAnswer
        let rowKey = AnyHashable(item.id)

        let rowView = VStack(alignment: .leading, spacing: DS.Space.s2) {
            QuestionReviewHeader(
                qNum: item.qNum, isCorrect: item.isCorrect, isGuessed: item.isGuessed,
                userAnswer: LegacyReviewRecovery.normalizeAnswerDisplay(item.userAnswer),
                correctAnswer: normalizedCorrect, isSelected: card.isSelected,
                skill: card.skill, audioTimestampSec: card.audioTimestampSec, isAudioReady: card.isAudioReady,
                shouldShowErrorPicker: shouldShowErrorPicker, errorCode: item.effectiveErrorType,
                controlsRevealed: isErrorMenuOpen || (coordinatorRevealed ?? (card.isSelected || isHovered)),
                clip: card.clipContext, onSelect: card.onSelect, onPlayAudio: card.onPlayAudio,
                onToggleGuessed: card.onToggleGuessed, onUpdateErrorType: card.onUpdateErrorType,
                onErrorMenuOpenChanged: { open in
                    isErrorMenuOpen = open
                    if open { focusCoordinator?.activeRowId = rowKey }
                    else if focusCoordinator?.activeRowId == rowKey { focusCoordinator?.activeRowId = nil }
                }
            )
            if hasProse || !pairs.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    if hasProse {
                        ExplanationProse(
                            diagnosis: trimmedDiagnosis, correctAnswer: normalizedCorrect, clip: card.clipContext, onTap: card.onSelect
                        )
                    }
                    if !pairs.isEmpty {
                        paraphraseTableView(pairs: pairs, sourceUnitTitle: sourceUnitTitle)
                            .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                            .padding(.top, hasProse ? DS.Space.s4 : 0)
                    }
                }
                .reviewLeadingFill()
            }
        }
        .reviewLeadingFill()
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                    .fill(card.isSelected ? DS.Color.fillHover : Color.clear)
                    .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: card.isSelected)
                    .padding(-DS.Space.s3).allowsHitTesting(false)
                if card.clipContext != nil { Color.clear.contentShape(Rectangle()).onTapGesture(perform: card.onSelect) }
            }
        }

        Group {
            if card.clipContext != nil { rowView }
            else { rowView.contentShape(Rectangle()).onTapGesture(perform: card.onSelect) }
        }
        .onHover { hovering in
            isHovered = hovering
            if hovering { focusCoordinator?.hoveredRowId = rowKey }
            else if focusCoordinator?.hoveredRowId == rowKey { focusCoordinator?.hoveredRowId = nil }
        }
        .contextMenu {
            if item.isCorrect { Button(item.isGuessed ? "取消蒙对" : "标记为蒙对", action: card.onToggleGuessed) }
        }
    }

    private func paraphraseTableView(pairs: [ParaphrasePair], sourceUnitTitle: String) -> some View {
        let rows = pairs.enumerated().map {
            ReviewComparisonRow(id: $0, left: $1.question.trimmedReviewText, right: $1.source.trimmedReviewText)
        }
        let tapHandler: ((ReviewComparisonRow) -> Void)? = card.onTapParaphrase.map { handler in
            { row in handler(pairs.indices.contains(row.id) ? pairs[row.id].source : row.right) }
        }
        return ReviewComparisonTable(
            leftHeader: "题干", rightHeader: card.paraphraseSourceHeader, rows: rows,
            clip: card.clipContext, leftMenuTitle: "题干表达", rightMenuTitle: sourceUnitTitle,
            showsLeadBar: false, showsHeader: false, onTapRow: tapHandler
        ) { row, isRowHovered in
            if let onQuickClip = card.onQuickClipParaphrase {
                DSIconButton(.frame5, label: "收入", tooltip: "收入", layout: .compactSlot) {
                    onQuickClip(pairs.indices.contains(row.id) ? pairs[row.id] : ParaphrasePair(question: row.left, source: row.right))
                }
                .intentReveal(isVisible: isRowHovered, suppressedBy: focusCoordinator)
            }
        }
        .equatable()
    }
}
