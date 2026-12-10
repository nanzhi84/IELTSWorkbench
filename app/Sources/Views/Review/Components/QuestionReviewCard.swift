import AppKit
import IELTSData
import SwiftUI

struct QuestionReviewCard: View {
    let item: QuestionItem
    let skill: Skill
    var isSelected = false
    var predecodedAnchor: EvidenceAnchor? = nil
    var audioTimestampSec: Double? = nil
    var isAudioReady = false
    let focusCoordinator: ScrollReadingFocusCoordinator
    var scrollSpaceName = "reviewQuestionsViewport"
    var viewportHeight: CGFloat = 0
    let clipContext: ReviewQuestionClipContext
    let onSelect: () -> Void
    let onToggleGuessed: () -> Void
    let onUpdateErrorType: (String?) -> Void
    var onPlayAudio: (() -> Void)? = nil
    var onTapParaphrase: ((String) -> Void)? = nil
    let onQuickClipParaphrase: (ParaphrasePair) -> Void

    func hasSameRowContent(as other: QuestionReviewCard) -> Bool {
        item == other.item && skill == other.skill
            && isSelected == other.isSelected && predecodedAnchor == other.predecodedAnchor
            && audioTimestampSec == other.audioTimestampSec && isAudioReady == other.isAudioReady
            && (onPlayAudio != nil) == (other.onPlayAudio != nil)
            && (onTapParaphrase != nil) == (other.onTapParaphrase != nil)
            && clipContext.isStructurallyEqual(to: other.clipContext)
    }

    var body: some View {
        ObservedFocusQuestionRow(coordinator: focusCoordinator, card: self)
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
    let focusCoordinator: ScrollReadingFocusCoordinator
    let coordinatorRevealed: Bool

    static func == (lhs: QuestionReviewRowBody, rhs: QuestionReviewRowBody) -> Bool {
        lhs.card.hasSameRowContent(as: rhs.card)
            && lhs.focusCoordinator === rhs.focusCoordinator
            && lhs.coordinatorRevealed == rhs.coordinatorRevealed
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        let normalizedCorrect = LegacyReviewRecovery.normalizeAnswerDisplay(item.correctAnswer).nonEmptyReview ?? item.correctAnswer
        let rowKey = AnyHashable(item.id)

        VStack(alignment: .leading, spacing: DS.Space.s2) {
            QuestionReviewHeader(
                item: item, correctAnswer: normalizedCorrect, isSelected: card.isSelected,
                skill: card.skill, audioTimestampSec: card.audioTimestampSec, isAudioReady: card.isAudioReady,
                shouldShowErrorPicker: shouldShowErrorPicker,
                controlsRevealed: isErrorMenuOpen || coordinatorRevealed,
                clip: card.clipContext, onSelect: card.onSelect, onPlayAudio: card.onPlayAudio,
                onToggleGuessed: card.onToggleGuessed, onUpdateErrorType: card.onUpdateErrorType,
                onErrorMenuOpenChanged: { open in
                    isErrorMenuOpen = open
                    if open { focusCoordinator.activeRowId = rowKey }
                    else if focusCoordinator.activeRowId == rowKey { focusCoordinator.activeRowId = nil }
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
                        paraphraseTableView(pairs: pairs)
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
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: card.onSelect)
            }
        }
        .onHover { hovering in
            if hovering { focusCoordinator.hoveredRowId = rowKey }
            else if focusCoordinator.hoveredRowId == rowKey { focusCoordinator.hoveredRowId = nil }
        }
        .contextMenu {
            if item.isCorrect { Button(item.isGuessed ? "取消蒙对" : "标记为蒙对", action: card.onToggleGuessed) }
        }
    }

    private func paraphraseTableView(pairs: [ParaphrasePair]) -> some View {
        let pair: (ReviewComparisonRow) -> ParaphrasePair = { row in
            pairs.indices.contains(row.id) ? pairs[row.id] : ParaphrasePair(question: row.left, source: row.right)
        }
        let rows = pairs.enumerated().map {
            ReviewComparisonRow(id: $0, left: $1.question.trimmedReviewText, right: $1.source.trimmedReviewText)
        }
        let isListening = card.skill == .listening
        return ReviewComparisonTable(
            leftHeader: "题干", rightHeader: isListening ? "原音同义替换" : "原文同义替换", rows: rows,
            clip: card.clipContext, leftMenuTitle: "题干表达", rightMenuTitle: isListening ? "原音表达" : "原文表达",
            showsLeadBar: false, showsHeader: false,
            onTapRow: card.onTapParaphrase.map { handler in { handler(pair($0).source) } }
        ) { row, isRowHovered in
            DSIconButton(.frame5, label: "收入", tooltip: "收入", layout: .compactSlot) {
                card.onQuickClipParaphrase(pair(row))
            }
            .intentReveal(isVisible: isRowHovered, suppressedBy: focusCoordinator)
        }
        .equatable()
    }
}
