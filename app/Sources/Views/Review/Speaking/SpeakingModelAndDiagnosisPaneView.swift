import IELTSData
import SwiftUI

struct SpeakingModelAndDiagnosisPaneView: View, Equatable {
    private struct PrimaryContentVersion: Hashable {
        let sessionId: Int64
        let dataEpoch: Int
        let turnId: Int64
        let topScrollToken: UUID
        let clippedMatcherId: ObjectIdentifier
        let isLoadingInitial: Bool
        let recordedTurnCount: Int
        let totalTurnCount: Int
        let reduceMotion: Bool
    }

    private struct SecondaryContentVersion: Hashable {
        let sessionId: Int64
        let dataEpoch: Int
        let status: SpeakingStatus
        let clippedMatcherId: ObjectIdentifier
        let reduceMotion: Bool
    }

    let session: SpeakingSession
    let dataEpoch: Int
    let isLoadingInitial: Bool
    let activeTurn: PreparedSpeakingTurn?
    let recordedTurnCount: Int
    let totalTurnCount: Int
    let structuredReview: SpeakingSessionReviewPayload?
    @ObservedObject var rightTabStore: SubjectiveReviewRightTabStore
    let promptMirrorStore: SpeakingPromptMirrorStore
    let topScrollToken: UUID
    let audioController: SpeakingAudioPlaybackController
    let clipContext: ClippableTextContext
    let onToggleUpgradeClip: (SpeakingUpgradePhrase) -> Void
    let onToggleDirectClip: (String, String, String) -> Void
    let onScrollDismissOverlay: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session.id == rhs.session.id && lhs.session.topicTitle == rhs.session.topicTitle
            && lhs.session.partScope == rhs.session.partScope
            && lhs.session.status == rhs.session.status && lhs.dataEpoch == rhs.dataEpoch
            && lhs.isLoadingInitial == rhs.isLoadingInitial && lhs.activeTurn?.id == rhs.activeTurn?.id
            && lhs.recordedTurnCount == rhs.recordedTurnCount && lhs.totalTurnCount == rhs.totalTurnCount
            && lhs.structuredReview == rhs.structuredReview
            && lhs.rightTabStore === rhs.rightTabStore && lhs.promptMirrorStore === rhs.promptMirrorStore
            && lhs.topScrollToken == rhs.topScrollToken && lhs.audioController === rhs.audioController
            && lhs.clipContext.isStructurallyEqual(to: rhs.clipContext)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @StateObject private var readingFocusCoordinatorBox = UnobservedBox(ScrollReadingFocusCoordinator())

    private var readingFocusCoordinator: ScrollReadingFocusCoordinator { readingFocusCoordinatorBox.value }

    private static let scrollViewportSpace = "speakingModelScrollViewport"
    private static let diagnosisScrollViewportSpace = "speakingDiagnosisScrollViewport"
    private static let topScrollAnchorId = "speaking-right-top-anchor"
    private static let maxMirrorPromptHeight: CGFloat = 72

    private var hasSessionDiagnosis: Bool {
        structuredReview.map { !$0.isEmpty } ?? false
    }

    private var hasNextRules: Bool { !(structuredReview?.nextRules.isEmpty ?? true) }
    private var hasDiagnosisOrRules: Bool { hasSessionDiagnosis || hasNextRules }
    private var effectiveTab: SubjectiveReviewRightTab { hasDiagnosisOrRules ? rightTabStore.selectedTab : .modelAnswer }
    private var clippedMatcherId: ObjectIdentifier { ObjectIdentifier(clipContext.clippedMatcher) }

    private var nextRuleItems: [ReviewNextRuleItem] {
        (structuredReview?.nextRules ?? []).enumerated().map {
            ReviewNextRuleItem(id: "speaking-rule-\($0)", title: $1.title, detail: $1.detail)
        }
    }

    var body: some View {
        Group {
            if let turn = activeTurn {
                turnAndSessionStage(for: turn)
            } else if isLoadingInitial {
                DSLoadingState()
            } else if hasDiagnosisOrRules {
                sessionOnlyScrollView
            } else {
                DSEmptyState("暂无示范")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Color.canvas)
        .reviewPaneHover(isSurfaceActive: isSurfaceActive, hoverState: readingFocusCoordinator.paneHoverState)
        .onChange(of: session.id) { _, _ in readingFocusCoordinator.reset() }
        .onChange(of: activeTurn?.id) { _, _ in if effectiveTab == .modelAnswer { readingFocusCoordinator.reset() } }
        .onChange(of: effectiveTab) { _, _ in
            LocalDictionaryPopoverPresenter.shared.dismiss()
            readingFocusCoordinator.reset()
        }
    }

    private func turnAndSessionStage(for turn: PreparedSpeakingTurn) -> some View {
        let currentTab = effectiveTab
        let primaryKey = PrimaryContentVersion(
            sessionId: session.id, dataEpoch: dataEpoch, turnId: turn.id, topScrollToken: topScrollToken,
            clippedMatcherId: clippedMatcherId, isLoadingInitial: isLoadingInitial,
            recordedTurnCount: recordedTurnCount, totalTurnCount: totalTurnCount, reduceMotion: reduceMotion
        )
        let secondaryKey = SecondaryContentVersion(
            sessionId: session.id, dataEpoch: dataEpoch, status: session.status,
            clippedMatcherId: clippedMatcherId, reduceMotion: reduceMotion
        )

        return VStack(alignment: .leading, spacing: 0) {
            headerRow(for: turn, currentTab: currentTab).reviewProseHeaderFrame()

            ReviewRetainedTabStage(
                recordIdentity: AnyHashable(session.id), activeTab: currentTab,
                showsPrimary: true, showsSecondary: hasDiagnosisOrRules,
                primaryVersion: AnyHashable(primaryKey), secondaryVersion: AnyHashable(secondaryKey),
                reduceMotion: reduceMotion
            ) {
                modelAnswerScrollView(for: turn)
            } secondary: {
                sessionDiagnosisScrollView
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func modelAnswerScrollView(for turn: PreparedSpeakingTurn) -> some View {
        let hasModelText = !turn.trimmedModelAnswer.isEmpty
        let modelAsset = turn.audioAsset(for: .modelAnswer)
        let hasExpectedModelAudio = !turn.turn.modelAnswerAudioLocalPath.dsTrimmed.isEmpty
        let hasModelAudio = modelAsset != nil || hasExpectedModelAudio
        let isUngradedStatus = (session.status == .recorded && !hasSessionDiagnosis) || turn.isRecordedButUngraded
        let hasMainContent = hasModelText || isUngradedStatus || turn.isUnrecorded || !hasModelAudio

        return ScrollViewReader { scrollProxy in
            ReviewProseScrollPane(
                coordinateSpaceName: Self.scrollViewportSpace, coordinator: readingFocusCoordinator,
                topPadding: 0, onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topScrollAnchorId)
                    if hasModelText || hasModelAudio {
                        mirrorMetaSlot(for: turn, hasModelText: hasModelText, hasModelAudio: hasModelAudio)
                    }
                    if let modelAsset {
                        SpeakingAudioPlayerBar(
                            controller: audioController,
                            trackId: SpeakingAudioTrackID(turnId: turn.id, kind: .modelAnswer),
                            localURL: modelAsset.url, label: "示范音频", knownDuration: modelAsset.duration
                        )
                        .padding(.top, hasModelText ? DS.Space.s3 : 0)
                    } else if hasExpectedModelAudio {
                        AudioPlayerStatusRow(icon: .volumeSlash, message: "本地示范音频暂不可用")
                            .padding(.top, hasModelText ? DS.Space.s3 : 0)
                    }
                    if hasMainContent {
                        modelOrStatusBody(for: turn, hasModelText: hasModelText, isUngradedStatus: isUngradedStatus)
                            .padding(.top, (hasModelAudio || hasModelText) ? DS.Space.s6 : 0)
                    }
                    if !turn.upgradePhrases.isEmpty {
                        upgradeComparisonTable(for: turn)
                            .padding(.top, (hasMainContent || hasModelAudio || hasModelText) ? DS.Space.s6 : 0)
                    }
                }
                .padding(.top, DS.Space.s6)
            }
            .onChange(of: topScrollToken) { _, _ in
                reviewWithoutAnimation { scrollProxy.scrollTo(Self.topScrollAnchorId, anchor: .top) }
            }
        }
    }

    private var sessionDiagnosisScrollView: some View {
        ReviewProseScrollPane(
            coordinateSpaceName: Self.diagnosisScrollViewportSpace, coordinator: readingFocusCoordinator,
            topPadding: 0, onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
        ) {
            sessionDiagnosisContent(includeHeader: false).padding(.top, DS.Space.s6)
        }
    }

    private func sessionDiagnosisContent(includeHeader: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if includeHeader {
                Text("整场诊断")
                    .font(DS.Font.title).foregroundStyle(DS.Color.ink)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: DS.Space.primaryButtonHeight)
            }
            if hasSessionDiagnosis { sessionDiagnosisBody.padding(.top, includeHeader ? DS.Space.s6 : 0) }
            if hasNextRules {
                ReviewNextRulesList(rules: nextRuleItems, clip: clipContext)
                    .padding(.top, hasSessionDiagnosis ? DS.Space.s9 : (includeHeader ? DS.Space.s6 : 0))
            }
        }
    }

    private var sessionOnlyScrollView: some View {
        ReviewProseScrollPane(
            coordinateSpaceName: Self.diagnosisScrollViewportSpace, coordinator: readingFocusCoordinator,
            onScrollActivity: onScrollDismissOverlay, onClearSelection: clipContext.clearSelectionAndOverlay
        ) {
            sessionDiagnosisContent(includeHeader: true)
        }
    }

    private func headerRow(for turn: PreparedSpeakingTurn, currentTab: SubjectiveReviewRightTab) -> some View {
        let isModelTab = currentTab == .modelAnswer
        let estBand = session.status != .recorded ? turn.analysis?.estimatedBand.flatMap { $0.isFinite ? $0 : nil } : nil

        return SpeakingModelHeaderRevealLeaf(
            scrollState: readingFocusCoordinator.scrollState,
            paneHoverState: readingFocusCoordinator.paneHoverState
        ) { isScrolling, isPaneHovered, isProximityRevealed in
            HStack(alignment: .center, spacing: DS.Space.s2) {
                ReviewPaneTitleTabs(
                    primaryTitle: "示范作答", secondaryTitle: "整场诊断",
                    showsPrimary: true, showsSecondary: hasDiagnosisOrRules, selection: currentTab,
                    onSelect: rightTabStore.select
                )
                Spacer(minLength: DS.Space.s4)
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    if !turn.trimmedModelAnswer.isEmpty {
                        let isModelClipped = clipContext.isPhraseClipped(turn.trimmedModelAnswer)
                        DSIconButton(
                            isModelClipped ? .frame5Filled : .frame5,
                            label: isModelClipped ? "取消收录整段示范" : "收入整段示范",
                            tooltip: isModelClipped ? "取消收录" : "收入整段示范",
                            layout: .compactSlot,
                            isActive: isModelClipped
                        ) {
                            onToggleDirectClip(turn.trimmedModelAnswer, turn.trimmedModelAnswer, "示范作答")
                        }
                        .obsControlId("speaking.clip_model_answer")
                        .intentReveal(
                            isVisible: isModelTab && !isScrolling && (isPaneHovered || isProximityRevealed || isModelClipped)
                        )
                    }
                    if let estBand {
                        Text("单题 \(ReviewFormatting.band(estBand))")
                            .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).fixedSize()
                    }
                }
                .opacity(isModelTab ? 1 : 0)
                .allowsHitTesting(isModelTab)
                .animation(SubjectiveTabMotion.indicatorAnimation(reduceMotion: reduceMotion), value: isModelTab)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: DS.Space.primaryButtonHeight)
        }
    }

    private func mirrorMetaSlot(for turn: PreparedSpeakingTurn, hasModelText: Bool, hasModelAudio: Bool) -> some View {
        SpeakingMirrorMetaSlotLeaf(
            promptMirrorStore: promptMirrorStore, turnId: turn.id, hasModelText: hasModelText,
            hasModelAudio: hasModelAudio, wordCount: turn.modelAnswerWordCount, maxMirrorPromptHeight: Self.maxMirrorPromptHeight
        )
    }

    @ViewBuilder
    private func modelOrStatusBody(for turn: PreparedSpeakingTurn, hasModelText: Bool, isUngradedStatus: Bool) -> some View {
        if hasModelText {
            ClippableText(
                turn.trimmedModelAnswer, style: .reading,
                clippableTargets: turn.modelAnswerClippableTargets, menuTitle: "整段示范", clip: clipContext
            )
        } else if isUngradedStatus {
            Text("已录制 \(recordedTurnCount) / \(totalTurnCount) 题，打开 Antigravity 生成逐题批改、示范作答与整场诊断")
                .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                .frame(maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .topLeading)
        } else {
            Text(turn.isUnrecorded ? "本题未作答" : "本题暂无示范作答")
                .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                .frame(maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .topLeading)
        }
    }

    private var sessionDiagnosisBody: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            if let review = structuredReview, !review.isEmpty {
                if let diag = review.executiveDiagnosis.dsNonEmpty { ClippableText(diag, clip: clipContext) }
                if !review.criteria.isEmpty {
                    ReviewCriteriaDiagnosisList(
                        items: review.criteria.map {
                            .init(
                                id: $0.id, title: SpeakingDisplayFormatting.criterionDisplayTitle(for: $0),
                                score: $0.score, summary: $0.summary
                            )
                        },
                        clip: clipContext
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func upgradeComparisonTable(for turn: PreparedSpeakingTurn) -> some View {
        let phrases = turn.upgradePhrases
        let rows = phrases.enumerated().map {
            ReviewComparisonRow(id: $0, left: $1.original.dsNonEmpty ?? "—", right: $1.upgraded)
        }
        return ReviewComparisonTable(
            leftHeader: "原表达", rightHeader: "升档表达", rows: rows,
            clip: upgradeClipContext(for: phrases), leftMenuTitle: "原表达", rightMenuTitle: "升档表达", onTapRow: nil
        ) { row, isRowHovered in
            if phrases.indices.contains(row.id) {
                let phrase = phrases[row.id]
                let hint = phrase.noteHint.dsTrimmed
                let isClipped = clipContext.isPhraseClipped(phrase.upgraded)
                let tooltip = isClipped ? "取消收录" : (hint.isEmpty ? "收入词句" : "收入词句：\(hint)")
                DSIconButton(
                    isClipped ? .frame5Filled : .frame5,
                    label: isClipped ? "取消收录" : "收入词句",
                    tooltip: tooltip,
                    layout: .flushSlot,
                    isActive: isClipped
                ) {
                    onToggleUpgradeClip(phrase)
                }
                .obsControlId("speaking.clip_upgrade_phrase")
                .intentReveal(isVisible: isRowHovered || isClipped, suppressedBy: readingFocusCoordinator)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .equatable()
    }

    private func upgradeClipContext(for phrases: [SpeakingUpgradePhrase]) -> ClippableTextContext {
        ClippableTextContext(
            clippedTexts: clipContext.clippedTexts, overlayAnchorRef: clipContext.overlayAnchorRef,
            selectionCoordinator: clipContext.selectionCoordinator,
            onClipSelection: { clipContext.onClipSelection(Self.enrichUpgradeClipPayload($0, phrases: phrases)) },
            onQuickClip: { clipContext.onQuickClip(Self.enrichUpgradeClipPayload($0, phrases: phrases)) },
            onToggleDirectClip: { clipContext.onToggleDirectClip(Self.enrichUpgradeClipPayload($0, phrases: phrases)) },
            onClearSelection: clipContext.onClearSelection, onLookUp: clipContext.onLookUp
        )
    }

    private static func enrichUpgradeClipPayload(
        _ payload: ReviewClipSelectionPayload, phrases: [SpeakingUpgradePhrase]
    ) -> ReviewClipSelectionPayload {
        let cleanContext = payload.contextSentence.dsTrimmed
        let existingNote = payload.noteHint.dsTrimmed
        let matchSpec: (context: String, fallbackNote: String)? =
            phrases.first(where: { $0.upgraded.dsTrimmed == cleanContext }).map { m in
                let hint = m.noteHint.dsTrimmed
                let orig = m.original.dsTrimmed
                return (m.upgradedContextSentence.dsTrimmed, !hint.isEmpty ? hint : (orig.isEmpty ? "" : "原表达：\(orig)"))
            }
            ?? phrases.first(where: { !$0.original.dsTrimmed.isEmpty && $0.original.dsTrimmed == cleanContext }).map { m in
                let upg = m.upgraded.dsTrimmed
                return (m.originalContextSentence.dsTrimmed, upg.isEmpty ? "" : "升档表达：\(upg)")
            }
        guard let matchSpec else { return payload }
        let finalContext = matchSpec.context.isEmpty ? payload.contextSentence : matchSpec.context
        let range = StudyClip.resolveHighlightRange(
            selectedText: payload.selectedText, contextSentence: finalContext,
            start: payload.highlightStart, end: payload.highlightEnd
        )
        return ReviewClipSelectionPayload(
            selectedText: payload.selectedText, contextSentence: finalContext,
            highlightStart: range.start, highlightEnd: range.end,
            noteHint: existingNote.isEmpty ? matchSpec.fallbackNote : existingNote, anchorRect: payload.anchorRect
        )
    }
}

private struct SpeakingModelHeaderRevealLeaf<Content: View>: View {
    @ObservedObject var scrollState: ScrollReadingFocusCoordinator.ScrollActivityState
    @ObservedObject var paneHoverState: ScrollReadingFocusCoordinator.PaneHoverState
    let content: (_ isScrolling: Bool, _ isPaneHovered: Bool, _ isProximityRevealed: Bool) -> Content

    var body: some View {
        let isScrolling = scrollState.isScrolling
        let isPaneHovered = paneHoverState.isHovered
        IntentRevealContainer(
            isSelectedOrActive: false, isSuppressed: isScrolling, proximityOutset: 48
        ) { isProximityRevealed in
            content(isScrolling, isPaneHovered, isProximityRevealed)
        }
    }
}

private struct SpeakingMirrorMetaSlotLeaf: View {
    @ObservedObject var promptMirrorStore: SpeakingPromptMirrorStore
    let turnId: Int64
    let hasModelText: Bool
    let hasModelAudio: Bool
    let wordCount: Int
    let maxMirrorPromptHeight: CGFloat

    var body: some View {
        let promptHeight = promptMirrorStore.height(for: turnId)
        let isMirrorEnabled = promptHeight > 0 && promptHeight <= maxMirrorPromptHeight
        let minHeight = isMirrorEnabled ? max(promptHeight, DS.Font.lh20) : DS.Font.lh20
        if hasModelText {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                Text("Band 7+ 示范")
                Text("\(wordCount) 词")
            }
            .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
        } else if hasModelAudio && isMirrorEnabled {
            Color.clear.frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading).padding(.bottom, DS.Space.s3)
        }
    }
}
