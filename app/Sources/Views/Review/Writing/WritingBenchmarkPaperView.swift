import AppKit
import IELTSData
import SwiftUI

struct WritingBenchmarkPaperView: View, Equatable {
    private struct ContentVersion: Hashable {
        let submissionId: Int64
        let dataEpoch: UInt64
        let status: WritingStatus
        let taskType: WritingTaskType?
        let clippedMatcherId: ObjectIdentifier
        let reduceMotion: Bool
    }

    private struct CacheKey: Hashable {
        let submissionId: Int64
        let review: WritingReviewPayload
    }

    private static let benchmarkCache = BoundedValueCache<CacheKey, [[ReviewClippableTarget]]>(countLimit: 4)

    let submission: WritingSubmission
    let dataEpoch: UInt64
    let review: WritingReviewPayload?
    @ObservedObject var rightTabStore: SubjectiveReviewRightTabStore
    let clipContext: ClippableTextContext
    let onScrollDismissOverlay: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.submission.id == rhs.submission.id && lhs.submission.testName == rhs.submission.testName
            && lhs.submission.sourceUrl == rhs.submission.sourceUrl && lhs.submission.status == rhs.submission.status
            && lhs.submission.taskType == rhs.submission.taskType && lhs.submission.wordCount == rhs.submission.wordCount
            && lhs.dataEpoch == rhs.dataEpoch
            && lhs.review == rhs.review && lhs.rightTabStore === rhs.rightTabStore
            && lhs.clipContext.isStructurallyEqual(to: rhs.clipContext)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var scrollFocusCoordinatorBox = UnobservedBox(ScrollReadingFocusCoordinator())

    private var scrollFocusCoordinator: ScrollReadingFocusCoordinator { scrollFocusCoordinatorBox.value }

    private static let scrollViewportSpace = "writingBenchmarkScrollViewport"
    private static let diagnosisScrollViewportSpace = "writingDiagnosisScrollViewport"

    private var hasStructuredRightContent: Bool {
        guard let review else { return false }
        return !review.modelEssay.isEmpty || !review.criteria.isEmpty
            || !review.nextRules.isEmpty || !review.executiveDiagnosis.dsTrimmed.isEmpty
    }

    private func contentVersion(taskType: WritingTaskType?) -> AnyHashable {
        AnyHashable(ContentVersion(
            submissionId: submission.id, dataEpoch: dataEpoch, status: submission.status,
            taskType: taskType, clippedMatcherId: ObjectIdentifier(clipContext.clippedMatcher), reduceMotion: reduceMotion
        ))
    }

    var body: some View {
        Group {
            if let review, hasStructuredRightContent { structuredBody(for: review) } else { fallbackBody }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Color.canvas)
        .onChange(of: submission.id) { _, _ in scrollFocusCoordinator.reset() }
        .onChange(of: rightTabStore.selectedTab) { _, _ in scrollFocusCoordinator.reset() }
        .onDisappear { scrollFocusCoordinator.reset() }
    }

    private func structuredBody(for review: WritingReviewPayload) -> some View {
        let trimmedExec = review.executiveDiagnosis.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasModelEssay = !review.modelEssay.isEmpty
        let hasDiagnosis = !trimmedExec.isEmpty || !review.criteria.isEmpty
        let hasNextRules = !review.nextRules.isEmpty
        let hasDiagnosisOrRules = hasDiagnosis || hasNextRules
        let effectiveTab: SubjectiveReviewRightTab = (hasModelEssay && hasDiagnosisOrRules)
            ? rightTabStore.selectedTab : (hasModelEssay ? .modelAnswer : .diagnosis)

        return VStack(alignment: .leading, spacing: 0) {
            ReviewPaneTitleTabs(
                primaryTitle: "示范作答", secondaryTitle: "整场诊断",
                showsPrimary: hasModelEssay, showsSecondary: hasDiagnosisOrRules, selection: effectiveTab,
                onSelect: rightTabStore.select
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: DS.Space.primaryButtonHeight)
            .reviewProseHeaderFrame()

            ReviewRetainedTabStage(
                recordIdentity: AnyHashable(submission.id), activeTab: effectiveTab,
                showsPrimary: hasModelEssay, showsSecondary: hasDiagnosisOrRules,
                primaryVersion: contentVersion(taskType: nil), secondaryVersion: contentVersion(taskType: submission.taskType),
                reduceMotion: reduceMotion
            ) {
                modelEssayScrollView(for: review)
            } secondary: {
                diagnosisScrollView(
                    executiveDiagnosis: trimmedExec, review: review, hasDiagnosis: hasDiagnosis, hasNextRules: hasNextRules
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func modelEssayScrollView(for review: WritingReviewPayload) -> some View {
        let prepared = Self.preparedTargets(for: submission.id, review: review)
        let reusablePatterns = review.modelEssay.reusablePatterns.filter { !$0.pattern.dsTrimmed.isEmpty }
        return ReviewProseScrollPane(
            coordinateSpaceName: Self.scrollViewportSpace, coordinator: scrollFocusCoordinator,
            topPadding: DS.Space.s6, onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if !review.modelEssay.paragraphs.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Space.s4) {
                        ForEach(Array(review.modelEssay.paragraphs.enumerated()), id: \.offset) { idx, paragraph in
                            modelParagraphRow(paragraph, targets: idx < prepared.count ? prepared[idx] : [])
                        }
                    }
                }
                if !reusablePatterns.isEmpty {
                    WritingReusablePatternsSection(
                        patterns: reusablePatterns,
                        clipContext: clipContext,
                        focusCoordinator: scrollFocusCoordinator
                    )
                    .padding(.top, review.modelEssay.paragraphs.isEmpty ? 0 : DS.Space.s9)
                }
            }
        }
    }

    private func diagnosisScrollView(
        executiveDiagnosis: String, review: WritingReviewPayload, hasDiagnosis: Bool, hasNextRules: Bool
    ) -> some View {
        ReviewProseScrollPane(
            coordinateSpaceName: Self.diagnosisScrollViewportSpace, coordinator: scrollFocusCoordinator,
            topPadding: DS.Space.s6, onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if hasDiagnosis {
                    diagnosisSection(executiveDiagnosis: executiveDiagnosis, criteria: review.criteria, clip: clipContext)
                }
                if hasNextRules {
                    let ruleItems = review.nextRules.enumerated().map {
                        ReviewNextRuleItem(id: "writing-rule-\($0)", title: $1.title, detail: $1.detail)
                    }
                    ReviewNextRulesList(rules: ruleItems, clip: clipContext)
                        .padding(.top, hasDiagnosis ? DS.Space.s9 : 0)
                }
            }
        }
    }

    private func diagnosisSection(
        executiveDiagnosis: String, criteria: [ReviewCriterionFeedback], clip: ClippableTextContext
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            if !executiveDiagnosis.isEmpty {
                ClippableText(executiveDiagnosis, style: .body, tone: .ink, menuTitle: "整段", clip: clip)
            }
            if !criteria.isEmpty {
                let items = criteria.map {
                    ReviewCriterionDiagnosisItem(
                        id: $0.id, title: Self.criterionDisplayTitle(for: $0, taskType: submission.taskType),
                        score: nil, summary: $0.summary
                    )
                }
                ReviewCriteriaDiagnosisList(items: items, clip: clip)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func modelParagraphRow(_ paragraph: WritingModelParagraph, targets: [ReviewClippableTarget]) -> some View {
        ClippableText(paragraph.text, style: .reading, clippableTargets: targets, clip: clipContext)
    }

    @ViewBuilder
    private var fallbackBody: some View {
        if submission.status == .submitted {
            let summary = submission.wordCount > 0
                ? "已提交 \(submission.wordCount) 词，打开 Antigravity 生成逐句批改、示范作答与整场诊断"
                : "已提交作答，打开 Antigravity 生成逐句批改、示范作答与整场诊断"
            DSEmptyState(summary)
        } else {
            DSEmptyState("暂无诊断")
        }
    }

    private static func criterionDisplayTitle(for criterion: ReviewCriterionFeedback, taskType: WritingTaskType) -> String {
        switch criterion.code.dsTrimmed.uppercased() {
        case "TA", "TR": taskType == .task1 ? "任务完成" : "任务回应"
        case "CC": "连贯衔接"
        case "LR": "词汇资源"
        case "GRA": "语法准确"
        default: criterion.displayName.isEmpty ? "评分项" : criterion.displayName
        }
    }

    private static func preparedTargets(for submissionId: Int64, review: WritingReviewPayload) -> [[ReviewClippableTarget]] {
        benchmarkCache.getOrInsert(CacheKey(submissionId: submissionId, review: review)) {
            review.modelEssay.paragraphs.map { paragraph in
                ReviewTextSpanSearch.buildClippableTargets(in: paragraph.text, items: paragraph.highlights.map { highlight in
                    (highlight.phrase, paragraph.text, highlight.meaningHint)
                })
            }
        }
    }
}

private enum WritingReusablePatternFormatter {
    private struct CacheKey: Hashable {
        let pattern: String
        let appearance: String
    }

    private static let placeholderRegex = try? NSRegularExpression(pattern: #"\[[^\[\]\n]+\]"#)
    private static let attributedCache = BoundedValueCache<CacheKey, NSAttributedString>(
        countLimit: 128, label: "WritingReusablePatternFormatter"
    )

    @MainActor
    static func nsAttributedPattern(_ pattern: String) -> NSAttributedString {
        let appearance = NSApp?.effectiveAppearance.name.rawValue ?? ""
        let key = CacheKey(pattern: pattern, appearance: appearance)
        return attributedCache.getOrInsert(key) {
            let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingReading)
            let baseAttrs: [NSAttributedString.Key: Any] = [
                .font: DS.Font.nsReadingStrong,
                .foregroundColor: DS.Color.nsInk,
                .paragraphStyle: paragraph,
            ]
            let slotAttrs: [NSAttributedString.Key: Any] = [
                .font: DS.Font.nsReading,
                .foregroundColor: DS.Color.nsInkSecondary,
                .paragraphStyle: paragraph,
            ]
            let mutable = NSMutableAttributedString(string: pattern, attributes: baseAttrs)
            if let matches = placeholderRegex?.matches(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)) {
                for match in matches where match.range.location != NSNotFound && match.range.length > 0 {
                    mutable.setAttributes(slotAttrs, range: match.range)
                }
            }
            return NSAttributedString(attributedString: mutable)
        }
    }
}

private struct WritingReusablePatternsSection: View {
    let patterns: [WritingReusablePattern]
    let clipContext: ClippableTextContext
    let focusCoordinator: ScrollReadingFocusCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            Text("可复用句式")
                .font(DS.Font.title)
                .foregroundStyle(DS.Color.ink)
            VStack(alignment: .leading, spacing: DS.Space.s6) {
                ForEach(Array(patterns.enumerated()), id: \.offset) { idx, item in
                    WritingReusablePatternRow(
                        index: idx,
                        item: item,
                        clipContext: clipContext,
                        focusCoordinator: focusCoordinator
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WritingReusablePatternRow: View {
    let index: Int
    let item: WritingReusablePattern
    let clipContext: ClippableTextContext
    let focusCoordinator: ScrollReadingFocusCoordinator

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var isHovered = false

    private var pattern: String { item.pattern.dsTrimmed }
    private var usage: String { item.usage.dsTrimmed }
    private var example: String { item.example.dsTrimmed }

    var body: some View {
        let isClipped = clipContext.isPhraseClipped(pattern)
        let isActionRevealed = (isSurfaceActive && isHovered) || isClipped
        let showExample = !example.isEmpty && example.caseInsensitiveCompare(pattern) != .orderedSame

        HStack(alignment: .top, spacing: DS.Space.s2) {
            Text("\(index + 1).")
                .font(DS.Font.readingStrong)
                .monospacedDigit()
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
                .frame(width: DS.Space.s6, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: DS.Space.s2) {
                HStack(alignment: .top, spacing: DS.Space.s2) {
                    patternTextView
                    clipButton(isClipped: isClipped, isActionRevealed: isActionRevealed)
                }
                if !usage.isEmpty {
                    ClippableText(usage, style: .reading, tone: .secondary, menuTitle: "用法", clip: clipContext)
                }
                if showExample {
                    WritingPatternExampleQuote(example: example, clipContext: clipContext)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering in
            let next = isSurfaceActive && hovering
            if isHovered != next { isHovered = next }
        }
        .onChange(of: isSurfaceActive) { _, active in if !active && isHovered { isHovered = false } }
        .onDisappear { if isHovered { isHovered = false } }
    }

    private var patternTextView: some View {
        ClippableText(
            contentKey: AnyHashable("writing-reusable-pattern-\(index)-\(pattern)"),
            lazyAttributed: { WritingReusablePatternFormatter.nsAttributedPattern(pattern) },
            menuTitle: "整条句式",
            sentenceMenuTitle: "整条句式",
            clip: patternClipContext
        )
    }

    private func clipButton(isClipped: Bool, isActionRevealed: Bool) -> some View {
        DSIconButton(
            isClipped ? .frame5Filled : .frame5,
            label: isClipped ? "取消收录" : "收入句式",
            tooltip: isClipped ? "取消收录" : "收入句式",
            layout: .flushSlot,
            isActive: isClipped
        ) {
            togglePatternClip()
        }
        .obsControlId("writing.clip_reusable_pattern")
        .intentReveal(isVisible: isActionRevealed, suppressedBy: focusCoordinator)
    }

    private var patternClipContext: ClippableTextContext {
        ClippableTextContext(
            clippedTexts: clipContext.clippedTexts,
            overlayAnchorRef: clipContext.overlayAnchorRef,
            selectionCoordinator: clipContext.selectionCoordinator,
            onClipSelection: { clipContext.onClipSelection(enrichPatternClipPayload($0)) },
            onQuickClip: { clipContext.onQuickClip(enrichPatternClipPayload($0)) },
            onToggleDirectClip: { clipContext.onToggleDirectClip(enrichPatternClipPayload($0)) },
            onClearSelection: clipContext.onClearSelection,
            onLookUp: clipContext.onLookUp
        )
    }

    private func enrichPatternClipPayload(_ payload: ReviewClipSelectionPayload) -> ReviewClipSelectionPayload {
        let selected = payload.selectedText.dsTrimmed
        let existingHint = payload.noteHint.dsTrimmed
        let useExampleContext = !example.isEmpty && selected.caseInsensitiveCompare(pattern) == .orderedSame
        let finalContext = useExampleContext ? example : payload.contextSentence
        let range = StudyClip.resolveHighlightRange(
            selectedText: payload.selectedText, contextSentence: finalContext,
            start: payload.highlightStart, end: payload.highlightEnd
        )
        return ReviewClipSelectionPayload(
            selectedText: payload.selectedText, contextSentence: finalContext,
            highlightStart: range.start, highlightEnd: range.end,
            noteHint: existingHint.isEmpty ? usage : existingHint,
            anchorRect: payload.anchorRect
        )
    }

    private func togglePatternClip() {
        guard let cleanPattern = pattern.dsNonEmpty else { return }
        let finalContext = example.dsNonEmpty ?? cleanPattern
        let range = StudyClip.resolveHighlightRange(
            selectedText: cleanPattern, contextSentence: finalContext, start: 0, end: cleanPattern.count
        )
        clipContext.onToggleDirectClip(.init(
            selectedText: cleanPattern, contextSentence: finalContext,
            highlightStart: range.start, highlightEnd: range.end,
            noteHint: usage, anchorRect: .zero
        ))
    }
}

private struct WritingPatternExampleQuote: View {
    let example: String
    let clipContext: ClippableTextContext

    var body: some View {
        WritingPatternLeadBarLayout {
            Capsule().fill(DS.Color.chartMuted).frame(width: 2)
            ClippableText(example, style: .reading, tone: .secondary, menuTitle: "范文例句", clip: clipContext)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WritingPatternLeadBarLayout: Layout {
    private static let offset = 2 + DS.Space.s3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let contentSize = subviews[1].sizeThatFits(.init(width: proposal.width.map { max(0, $0 - Self.offset) }, height: nil))
        return CGSize(width: proposal.width ?? (Self.offset + contentSize.width), height: contentSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: bounds.origin, proposal: .init(width: 2, height: bounds.height))
        subviews[1].place(
            at: CGPoint(x: bounds.minX + Self.offset, y: bounds.minY),
            proposal: .init(width: max(0, bounds.width - Self.offset), height: bounds.height)
        )
    }
}
