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
            && lhs.submission.feedbackMd == rhs.submission.feedbackMd && lhs.dataEpoch == rhs.dataEpoch
            && lhs.review == rhs.review && lhs.rightTabStore === rhs.rightTabStore
            && lhs.clipContext.isStructurallyEqual(to: rhs.clipContext)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var scrollFocusCoordinator = ScrollReadingFocusCoordinator()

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
        return ReviewProseScrollPane(
            coordinateSpaceName: Self.scrollViewportSpace, coordinator: scrollFocusCoordinator,
            topPadding: DS.Space.s6, onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
        ) {
            VStack(alignment: .leading, spacing: DS.Space.s4) {
                ForEach(Array(review.modelEssay.paragraphs.enumerated()), id: \.offset) { idx, paragraph in
                    modelParagraphRow(paragraph, targets: idx < prepared.count ? prepared[idx] : [])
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
        executiveDiagnosis: String, criteria: [WritingCriterionFeedback], clip: ClippableTextContext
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
        let trimmedFeedback = submission.feedbackMd.dsTrimmed
        if submission.status == .submitted && trimmedFeedback.isEmpty {
            let summary = submission.wordCount > 0
                ? "已提交 \(submission.wordCount) 词，打开 Antigravity 生成逐句批改、示范作答与整场诊断"
                : "已提交作答，打开 Antigravity 生成逐句批改、示范作答与整场诊断"
            DSEmptyState(summary)
        } else if !trimmedFeedback.isEmpty {
            ReviewProseScrollPane(
                coordinateSpaceName: Self.scrollViewportSpace, coordinator: scrollFocusCoordinator,
                onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
            ) {
                VStack(alignment: .leading, spacing: DS.Space.s6) {
                    Text("示范作答")
                        .font(DS.Font.title).foregroundStyle(DS.Color.ink)
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: DS.Space.primaryButtonHeight)
                    ReviewFlatMarkdownView(markdown: trimmedFeedback, style: .structured, clip: clipContext).equatable()
                }
            }
        } else {
            DSEmptyState("暂无诊断")
        }
    }

    private static func criterionDisplayTitle(for criterion: WritingCriterionFeedback, taskType: WritingTaskType) -> String {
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
            var hintsMap: [String: String] = [:]
            for item in review.sentences.flatMap(\.clippablePhrases) {
                let key = item.phrase.dsTrimmed.lowercased()
                if let hint = item.meaningHint.dsNonEmpty, !key.isEmpty, hintsMap[key] == nil { hintsMap[key] = hint }
            }
            return review.modelEssay.paragraphs.map { paragraph in
                ReviewTextSpanSearch.buildClippableTargets(in: paragraph.text, items: paragraph.highlights.map { raw in
                    let lower = raw.dsTrimmed.lowercased()
                    let fuzzy = lower.count >= 8
                        ? hintsMap.first { $0.key.contains(lower) || ($0.key.count >= 8 && lower.contains($0.key)) }?.value : nil
                    return (raw, paragraph.text, hintsMap[lower] ?? fuzzy ?? "")
                })
            }
        }
    }
}
