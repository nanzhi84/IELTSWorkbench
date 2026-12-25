import IELTSData
import SwiftUI

struct QuestionReviewCard: View {
    let item: QuestionItem
    var isSelected = false
    var predecodedAnchor: EvidenceAnchor? = nil
    var audioTimestampSec: Double? = nil
    let context: ObjectiveReviewColumnContext

    func hasSameRowContent(as other: QuestionReviewCard) -> Bool {
        item == other.item && isSelected == other.isSelected && predecodedAnchor == other.predecodedAnchor
            && audioTimestampSec == other.audioTimestampSec && context.isCardContentEqual(to: other.context)
    }

    var body: some View {
        let rowKey = AnyHashable(item.id)
        ObservedFocusQuestionRow(
            coordinator: context.focusCoordinator,
            rowRevealState: context.focusCoordinator.rowRevealState(for: rowKey),
            card: self
        )
    }
}

private struct ObservedFocusQuestionRow: View {
    let coordinator: ScrollReadingFocusCoordinator
    @ObservedObject var rowRevealState: ScrollReadingFocusCoordinator.RowRevealState
    let card: QuestionReviewCard

    var body: some View {
        let rowKey = AnyHashable(card.item.id)
        QuestionReviewRowBody(
            card: card, focusCoordinator: coordinator,
            coordinatorRevealed: card.isSelected || rowRevealState.isRevealed
        )
        .equatable()
        .background {
            ReviewScrollFocusRowReporter(
                rowId: rowKey, coordinateSpaceName: card.context.scrollSpaceName,
                viewportHeight: card.context.viewportHeight, coordinator: coordinator
            )
        }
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
    private var trimmedDiagnosis: String { item.agyDiagnosis.dsTrimmed }

    private var shouldShowErrorPicker: Bool {
        if !item.isCorrect { return true }
        let code = item.effectiveErrorType
        return !code.isEmpty && !(item.isGuessed && code == ListeningErrorType.guessedLucky.rawValue)
    }

    var body: some View {
        let anchor = card.predecodedAnchor ?? item.decodedEvidenceAnchor
        let pairs = (anchor?.paraphrasePairs ?? []).filter {
            !$0.question.dsTrimmed.isEmpty && !$0.source.dsTrimmed.isEmpty
        }
        let hasProse = !trimmedDiagnosis.isEmpty
        let normalizedCorrect = ObjectiveMaterialNormalizer.normalizeAnswerDisplay(item.correctAnswer).dsNonEmpty ?? item.correctAnswer
        let rowKey = AnyHashable(item.id)
        let ctx = card.context
        let selectSelf = { ctx.onSelectQuestion(item) }

        VStack(alignment: .leading, spacing: DS.Space.s2) {
            QuestionReviewHeader(
                item: item, correctAnswer: normalizedCorrect, isSelected: card.isSelected,
                audioTimestampSec: card.audioTimestampSec, shouldShowErrorPicker: shouldShowErrorPicker,
                controlsRevealed: isErrorMenuOpen || coordinatorRevealed, context: ctx,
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
                            diagnosis: trimmedDiagnosis, correctAnswer: normalizedCorrect, clip: ctx.clipContext, onTap: selectSelf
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
                Color.clear.contentShape(Rectangle()).obsTap(
                    controlId: "question_card",
                    meta: ["q_id": "\(item.id)", "q_num": "\(item.qNum)"],
                    action: selectSelf
                )
            }
        }
        .onHover { hovering in
            if hovering { focusCoordinator.hoveredRowId = rowKey }
            else if focusCoordinator.hoveredRowId == rowKey { focusCoordinator.hoveredRowId = nil }
        }
        .contextMenu {
            if item.isCorrect {
                let menuTitle = item.isGuessed ? "取消蒙对" : "标记为蒙对"
                Button(menuTitle) {
                    ObservabilityLifecycleBridge.shared.recorder?.recordClick(
                        controlId: "question_card_context_menu_toggle_guessed",
                        surface: "review.\(ctx.skill.rawValue)",
                        eventType: .menuAction,
                        entityType: "question",
                        entityId: "\(item.id)",
                        meta: [
                            "action": "select",
                            "item_title": menuTitle,
                            "q_num": "\(item.qNum)",
                            "log_id": "\(item.logId)",
                            "trigger": "context_menu",
                        ]
                    )
                    ctx.toggleGuessed(item, trigger: "context_menu")
                }
            }
        }
    }

    private func paraphraseTableView(pairs: [ParaphrasePair]) -> some View {
        let pair: (ReviewComparisonRow) -> ParaphrasePair = { row in
            pairs.indices.contains(row.id) ? pairs[row.id] : ParaphrasePair(question: row.left, source: row.right)
        }
        let rows = pairs.enumerated().map {
            ReviewComparisonRow(id: $0, left: $1.question.dsTrimmed, right: $1.source.dsTrimmed)
        }
        let ctx = card.context
        let isListening = ctx.skill == .listening
        return ReviewComparisonTable(
            leftHeader: "题干", rightHeader: isListening ? "原音同义替换" : "原文同义替换", rows: rows,
            clip: ctx.clipContext, leftMenuTitle: "题干表达", rightMenuTitle: isListening ? "原音表达" : "原文表达",
            showsLeadBar: false, showsHeader: false,
            onTapRow: ctx.onTapParaphrase.map { handler in { handler(item, pair($0).source) } }
        ) { row, isRowHovered in
            let isClipped = ctx.clipContext.isPhraseClipped(row.right)
            DSIconButton(
                isClipped ? .frame5Filled : .frame5,
                label: isClipped ? "取消收录" : "收入词句",
                tooltip: isClipped ? "取消收录" : "收入词句",
                layout: .compactSlot,
                isActive: isClipped
            ) {
                ctx.onQuickClipParaphrase(item, pair(row))
            }
            .obsControlId("paraphrase_quick_clip")
            .intentReveal(isVisible: isRowHovered || isClipped, suppressedBy: focusCoordinator)
        }
        .equatable()
    }
}
