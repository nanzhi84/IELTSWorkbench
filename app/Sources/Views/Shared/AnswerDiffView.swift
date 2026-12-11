import SwiftUI

private enum AnswerDisplayClassifier {
    private static let fixedShortTokens: Set<String> = ["TRUE", "FALSE", "NOT GIVEN", "YES", "NO", "NG"]

    static func isNoteAnswer(_ answer: String) -> Bool {
        let t = answer.dsTrimmed
        guard !t.isEmpty else { return false }
        return t.count > 24 || t.unicodeScalars.contains {
            let v = $0.value
            return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v)
                || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) || (0x20000...0x2EBEF).contains(v)
        }
    }

    static func isShortToken(_ answer: String) -> Bool {
        let t = answer.dsTrimmed
        guard !t.isEmpty else { return false }
        if fixedShortTokens.contains(t.uppercased()) { return true }
        let s = t.unicodeScalars
        if t.count == 1, let v = s.first?.value, (65...90).contains(v) || (97...122).contains(v) { return true }
        if t.count == 2 && s.allSatisfy({ (65...90).contains($0.value) }) { return true }
        return t.count <= 3 && s.allSatisfy({ (48...57).contains($0.value) })
    }
}

public struct AnswerDiffView: View {
    public enum State: Hashable, Sendable { case correct, guessed, wrong }

    public var userAnswer: String
    public var correctAnswer: String
    public var state: State
    public var isExpanded: Bool = false
    public var singleLine: Bool = false
    public var firstLineHeight: CGFloat = DS.Font.lh20
    public var clip: ClippableTextContext? = nil
    public var onTap: (() -> Void)? = nil

    private var displayUser: String { userAnswer.dsTrimmed }
    private var displayCorrect: String { correctAnswer.dsNonEmpty ?? correctAnswer }

    private func answerBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        AnswerFirstLineBoxLayout(firstLineHeight: DS.Font.lh20, boxHeight: firstLineHeight) { content() }
    }

    public var body: some View {
        switch state {
        case .correct: correctOnlyView(tone: .secondary, mark: nil)
        case .guessed:
            correctOnlyView(tone: .ink, mark: .guessed)
                .help("已标记为蒙对")
                .accessibilityLabel("蒙对：\(displayCorrect)")
        case .wrong: wrongDiffView
        }
    }

    private func correctOnlyView(tone: ClippableText.Tone, mark: DS.TextMark?) -> some View {
        let text = displayCorrect
        let isShort = AnswerDisplayClassifier.isShortToken(text)
        return answerBox {
            clippableOrPlain(
                text, tone: tone, mark: mark, lineLimit: singleLine ? 1 : nil,
                menuTitle: "答案", selectable: !isShort, allowClip: !isShort
            )
        }
    }

    @ViewBuilder
    private var wrongDiffView: some View {
        let user = displayUser
        let isTruncatedNote = AnswerDisplayClassifier.isNoteAnswer(user) && !isExpanded
        let arrow = Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
            .frame(width: DS.Space.s4, height: firstLineHeight, alignment: .center).fixedSize()
        if singleLine || isTruncatedNote {
            WrongAnswerDiffLayout(
                gap: DS.Space.s2, arrowWidth: DS.Space.s4, isTruncatedNote: isTruncatedNote, allowWrap: !singleLine
            ) {
                wrongUserView(user: user, isTruncatedNote: isTruncatedNote)
                arrow
                wrongCorrectView
            }
            .frame(minWidth: 0, alignment: .leading)
        } else {
            ReviewFlowLayout(horizontalSpacing: DS.Space.s2, verticalSpacing: DS.Space.s1) {
                wrongUserView(user: user, isTruncatedNote: false)
                HStack(alignment: .top, spacing: DS.Space.s2) {
                    arrow
                    wrongCorrectView
                }
            }
            .frame(minWidth: 0, alignment: .leading)
        }
    }

    private func wrongUserView(user: String, isTruncatedNote: Bool) -> some View {
        answerBox {
            if user.isEmpty {
                Text("—").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).fixedSize()
                    .help("未作答")
                    .accessibilityLabel("未作答")
            } else if AnswerDisplayClassifier.isShortToken(user) {
                let strikeOutset = -DS.Space.s1 * 0.5
                Text(user).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).fixedSize()
                    .overlay {
                        Rectangle().fill(DS.Color.inkSecondary).frame(height: 1)
                            .padding(.horizontal, strikeOutset).allowsHitTesting(false)
                    }
            } else {
                clippableOrPlain(
                    user, tone: .secondary, mark: .deleted, lineLimit: (isTruncatedNote || singleLine) ? 1 : nil,
                    menuTitle: "作答", selectable: true, allowClip: true
                )
                .dsOptionalHelp(isTruncatedNote ? user : nil)
            }
        }
    }

    private var wrongCorrectView: some View {
        let text = displayCorrect
        let isShort = AnswerDisplayClassifier.isShortToken(text)
        let keepSingleLine = singleLine || isShort
        return answerBox {
            Group {
                if let clip, !isShort {
                    ClippableText(
                        text, style: .bodyStrong, tone: .accent, maxLines: keepSingleLine ? 1 : nil,
                        menuTitle: "答案", fillsWidth: false, clip: clip, onTap: onTap
                    )
                } else {
                    Text(text).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent)
                        .lineLimit(keepSingleLine ? 1 : nil)
                        .fixedSize(horizontal: keepSingleLine, vertical: !keepSingleLine)
                        .textSelection(.enabled)
                }
            }
            .fixedSize(horizontal: keepSingleLine, vertical: false)
            .layoutPriority(2)
        }
        .layoutPriority(2)
    }

    @ViewBuilder
    private func clippableOrPlain(
        _ text: String, tone: ClippableText.Tone, mark: DS.TextMark?,
        lineLimit: Int?, menuTitle: String, selectable: Bool, allowClip: Bool
    ) -> some View {
        if allowClip, let clip {
            ClippableText(
                text, style: .body, tone: tone, mark: mark, maxLines: lineLimit,
                menuTitle: menuTitle, fillsWidth: false, clip: clip, onTap: onTap
            )
        } else {
            plainStyledText(text, color: tone.colors.swiftUI, mark: mark, lineLimit: lineLimit, selectable: selectable)
        }
    }

    @ViewBuilder
    private func plainStyledText(
        _ text: String, color: Color, mark: DS.TextMark?, lineLimit: Int?, selectable: Bool
    ) -> some View {
        let base = Text(text).font(DS.Font.body).foregroundStyle(color)
        let styled = (mark.map { base.textMark($0) } ?? base)
            .lineSpacing(DS.Font.lineSpacingBodyMultiline).multilineTextAlignment(.leading)
            .lineLimit(lineLimit).truncationMode(.tail)
        let sized = Group { if lineLimit == nil { styled.fixedSize(horizontal: false, vertical: true) } else { styled } }
        if selectable { sized.textSelection(.enabled) } else { sized }
    }
}

private struct AnswerFirstLineBoxLayout: Layout {
    var firstLineHeight: CGFloat = DS.Font.lh20
    var boxHeight: CGFloat = DS.Font.lh20

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let s = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let h = s.height <= boxHeight ? boxHeight : s.height + max(0, (boxHeight - firstLineHeight) * 0.5) * 2
        return CGSize(width: s.width, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let s = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let rawY = s.height <= boxHeight ? (boxHeight - s.height) * 0.5 : max(0, (boxHeight - firstLineHeight) * 0.5)
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + floor(rawY)),
            proposal: ProposedViewSize(width: min(bounds.width, s.width), height: s.height)
        )
    }
}

private struct WrongAnswerDiffLayout: Layout {
    let gap: CGFloat
    let arrowWidth: CGFloat
    let isTruncatedNote: Bool
    let allowWrap: Bool

    private func cap(_ refWidth: CGFloat) -> CGFloat { min(floor(refWidth * 0.45), 200) }

    private func natural(_ subviews: Subviews) -> (CGSize, CGSize, CGSize) {
        (
            subviews[0].sizeThatFits(.unspecified),
            subviews[1].sizeThatFits(.init(width: arrowWidth, height: nil)),
            subviews[2].sizeThatFits(.unspecified)
        )
    }

    private func plan(
        _ subviews: Subviews, width: CGFloat, refWidth: CGFloat, maxCapOnEqual: Bool
    ) -> (wraps: Bool, budget: CGFloat, user: CGSize, arrow: CGSize, correct: CGSize, rightW: CGFloat) {
        let (userNat, arrow, correct) = natural(subviews)
        let rightW = arrow.width + gap + correct.width
        let remaining = max(0, width - gap - rightW)
        let noteCap = (maxCapOnEqual && refWidth <= width + 0.5) ? 200 : cap(refWidth)
        let budget = min(userNat.width, isTruncatedNote ? min(noteCap, remaining) : remaining)
        let wraps = allowWrap && budget + gap + rightW > width + 0.5
        let fitW = wraps ? min(userNat.width, isTruncatedNote ? cap(refWidth) : width) : budget
        let user = subviews[0].sizeThatFits(ProposedViewSize(width: max(0, fitW), height: nil))
        return (wraps, wraps ? fitW : budget, user, arrow, correct, rightW)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        guard let pw = proposal.width, pw.isFinite else {
            let (u, a, c) = natural(subviews)
            let uw = isTruncatedNote ? min(u.width, 128) : u.width
            return CGSize(width: uw + gap + a.width + gap + c.width, height: max(u.height, a.height, c.height))
        }
        let p = plan(subviews, width: pw, refWidth: pw, maxCapOnEqual: false)
        let rightH = max(p.arrow.height, p.correct.height)
        return p.wraps
            ? CGSize(width: min(pw, max(p.user.width, p.rightW)), height: p.user.height + DS.Space.s1 + rightH)
            : CGSize(width: min(pw, p.user.width + gap + p.rightW), height: max(p.user.height, rightH))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let refW = proposal.width.flatMap { ($0.isFinite && $0 > bounds.width) ? $0 : nil } ?? bounds.width
        let p = plan(subviews, width: bounds.width, refWidth: refW, maxCapOnEqual: true)
        let placedW = p.wraps ? p.budget : min(p.budget, p.user.width)
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: max(0, placedW), height: p.user.height))
        let arrowX = p.wraps ? bounds.minX : (bounds.minX + placedW + gap)
        let rightY = p.wraps ? (bounds.minY + p.user.height + DS.Space.s1) : bounds.minY
        subviews[1].place(at: CGPoint(x: arrowX, y: rightY), proposal: ProposedViewSize(p.arrow))
        subviews[2].place(at: CGPoint(x: arrowX + p.arrow.width + gap, y: rightY), proposal: ProposedViewSize(p.correct))
    }
}
