import IELTSData
import SwiftUI

struct SpeakingUserAttemptPaneView: View, Equatable {
    let sessionId: Int64
    let dataEpoch: Int
    let isLoadingInitial: Bool
    let activeTurn: PreparedSpeakingTurn?
    let navItems: [SpeakingTurnNavItem]
    let navGroups: [SpeakingTurnNavGroup]
    @ObservedObject var expansionStore: ReviewSentenceExpansionStore
    let topScrollToken: UUID
    let audioController: SpeakingAudioPlaybackController
    let clipContext: ClippableTextContext
    let onSelectTurn: (Int64, String) -> Void
    let onDismissOverlaysForToggle: () -> Void
    let onPromptSlotHeightChanged: (CGFloat) -> Void
    let onToggleDirectClip: (String, String, String) -> Void
    let onScrollDismissOverlay: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionId == rhs.sessionId && lhs.dataEpoch == rhs.dataEpoch && lhs.isLoadingInitial == rhs.isLoadingInitial
            && lhs.activeTurn?.id == rhs.activeTurn?.id && lhs.navItems == rhs.navItems && lhs.navGroups == rhs.navGroups
            && lhs.expansionStore === rhs.expansionStore && lhs.topScrollToken == rhs.topScrollToken
            && lhs.audioController === rhs.audioController && lhs.clipContext.isStructurallyEqual(to: rhs.clipContext)
    }

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @Environment(\.observabilityRecorder) private var observabilityRecorder
    @StateObject private var readingFocusCoordinatorBox = UnobservedBox(ScrollReadingFocusCoordinator())
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var hasUserScrolled = false

    private var readingFocusCoordinator: ScrollReadingFocusCoordinator { readingFocusCoordinatorBox.value }

    private static let scrollViewportSpace = "speakingUserAttemptScrollViewport"
    private static let topScrollAnchorId = "speaking-left-top-anchor"

    private static func sentenceScrollId(turnId: Int64, unitIndex: Int) -> String { "speaking-sentence-\(turnId)-\(unitIndex)" }

    var body: some View {
        Group {
            if let turn = activeTurn {
                turnContentStream(for: turn)
            } else if isLoadingInitial {
                DSLoadingState()
            } else {
                DSEmptyState("暂无问答")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Color.canvas)
        .reviewPaneHover(isSurfaceActive: isSurfaceActive, hoverState: readingFocusCoordinator.paneHoverState)
        .onChange(of: sessionId) { _, _ in resetScrollFocus() }
        .onChange(of: activeTurn?.id) { _, _ in resetScrollFocus() }
    }

    private func resetScrollFocus() {
        hasUserScrolled = false
        readingFocusCoordinator.reset()
    }

    private func turnContentStream(for turn: PreparedSpeakingTurn) -> some View {
        let hasUserAudio = turn.audioAsset(for: .userAnswer) != nil || turn.turn.hasUserAudio
        let hasModelAudioRow = turn.audioAsset(for: .modelAnswer) != nil || !turn.turn.modelAnswerAudioLocalPath.dsTrimmed.isEmpty
        let showAudioRow = hasUserAudio || turn.isUnrecorded || hasModelAudioRow
        let hasPoints = !turn.effectiveSummaryText.isEmpty || !turn.mergedPointBullets.isEmpty
        let hasTranscript = !turn.sentenceUnits.isEmpty || !turn.trimmedTranscript.isEmpty || hasUserAudio
        let scope = AnyHashable(turn.id)

        return Group {
            ReviewSentenceScrollPane(
                coordinateSpaceName: Self.scrollViewportSpace, coordinator: readingFocusCoordinator,
                expansionStore: expansionStore, scope: scope, clipContext: clipContext,
                scrollViewportHeight: $scrollViewportHeight, hasUserScrolled: $hasUserScrolled,
                topScrollToken: topScrollToken, topScrollAnchorId: Self.topScrollAnchorId,
                onScrollDismissOverlay: onScrollDismissOverlay,
                scrollTargetId: { Self.sentenceScrollId(turnId: turn.id, unitIndex: $0) }
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topScrollAnchorId)
                    headerRow(for: turn)

                    promptSlot(for: turn)
                        .id("speaking-prompt-slot-\(turn.id)")
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height.isFinite ? proxy.size.height.rounded() : 0
                        } action: { nextHeight in
                            onPromptSlotHeightChanged(nextHeight)
                        }
                        .padding(.top, DS.Space.s6)

                    if showAudioRow { audioRow(for: turn).padding(.top, DS.Space.s3) }
                    if hasTranscript { transcriptSection(for: turn).padding(.top, DS.Space.s6) }
                    if hasPoints { turnPointsSection(for: turn).padding(.top, DS.Space.s6) }
                }
            }
        }
    }

    private func headerRow(for turn: PreparedSpeakingTurn) -> some View {
        let scope = AnyHashable(turn.id)
        let defaultIndex = turn.firstExpandableSentenceIndex
        let hasExpandable = defaultIndex != nil
        let expandedCount = expansionStore.expandedIndices(in: scope, defaultIndex: defaultIndex).count

        func variant(_ title: String, _ gap: CGFloat, _ style: SpeakingTurnSwitcher.LayoutStyle) -> some View {
            HStack(alignment: .center, spacing: 0) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text("我的作答").font(DS.Font.title).foregroundStyle(DS.Color.ink).fixedSize()
                    if hasExpandable {
                        SpeakingCollapseAllButton(
                            paneHoverState: readingFocusCoordinator.paneHoverState,
                            readingFocusCoordinator: readingFocusCoordinator,
                            title: title,
                            expandedCount: expandedCount
                        ) {
                            let beforeCount = expansionStore.expandedIndices(in: scope, defaultIndex: defaultIndex).count
                            onDismissOverlaysForToggle()
                            if expansionStore.collapseAll(in: scope, defaultIndex: defaultIndex) {
                                observabilityRecorder?.recordUIEvent(
                                    type: .reviewAction, entityType: "speaking_turn", entityId: "\(turn.id)",
                                    meta: [
                                        "skill": "speaking", "speaking_session_id": "\(sessionId)",
                                        "speaking_turn_id": "\(turn.id)", "action": "collapse_all_sentences",
                                        "collapsed_count": "\(beforeCount)", "trigger": "button",
                                    ],
                                    surface: "review.speaking", controlId: "speaking.collapse_all_sentences"
                                )
                            }
                        }
                    }
                }
                Spacer(minLength: gap)
                if navItems.count > 1 {
                    SpeakingTurnSwitcher(
                        items: navItems, groups: navGroups, selectedTurnId: turn.id, layoutStyle: style, onSelectTurn: onSelectTurn
                    )
                }
            }
        }

        return Group {
            if hasExpandable && navItems.count > 1 {
                ViewThatFits(in: .horizontal) {
                    variant("收起全部", DS.Space.s4, .tabs)
                    variant("收起", DS.Space.s3, .tabs)
                    variant("收起", DS.Space.s2, .tabs)
                    variant("收起全部", DS.Space.s4, .compactStepper)
                    variant("收起", DS.Space.s4, .compactStepper)
                    variant("收起", DS.Space.s2, .compactStepper)
                }
            } else {
                variant("收起全部", DS.Space.s4, .automatic)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: DS.Space.primaryButtonHeight)
    }

    @ViewBuilder
    private func promptSlot(for turn: PreparedSpeakingTurn) -> some View {
        let headline = turn.turn.part == 2 ? (turn.cueCardLines.first ?? "") : turn.trimmedQuestion
        let qAsset = turn.audioAsset(for: .question)
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            if !headline.isEmpty || qAsset != nil {
                HStack(alignment: headline.isEmpty ? .center : .top, spacing: DS.Space.s3) {
                    if !headline.isEmpty {
                        ClippableText(headline, style: .bodyStrong, menuTitle: "整题", clip: clipContext)
                            .frame(maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .topLeading)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if let qAsset {
                        SpeakingPromptInlineAudioTrigger(
                            controller: audioController,
                            trackId: SpeakingAudioTrackID(turnId: turn.id, kind: .question),
                            localURL: qAsset.url, knownDuration: qAsset.duration
                        )
                    }
                }
            }
            if turn.turn.part == 2 && turn.cueCardLines.count > 1 {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    ForEach(Array(turn.cueCardLines.dropFirst().enumerated()), id: \.offset) { _, line in
                        let cleaned = line.cleanedCueBulletLine
                        if !cleaned.isEmpty { ClippableText(cleaned, tone: .secondary, menuTitle: "整行", clip: clipContext) }
                    }
                }
                .padding(.leading, DS.Space.s6)
            }
        }
        .frame(maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .topLeading)
    }

    @ViewBuilder
    private func audioRow(for turn: PreparedSpeakingTurn) -> some View {
        if let userAsset = turn.audioAsset(for: .userAnswer) {
            SpeakingAudioPlayerBar(
                controller: audioController,
                trackId: SpeakingAudioTrackID(turnId: turn.id, kind: .userAnswer),
                localURL: userAsset.url, label: "我的录音", knownDuration: userAsset.duration
            )
        } else if turn.turn.hasUserAudio {
            AudioPlayerStatusRow(icon: .volumeSlash, message: "本地答题录音暂不可用")
        } else if turn.isUnrecorded {
            AudioPlayerStatusRow(icon: .volumeSlash, message: "尚未录制本题回答")
        } else if turn.audioAsset(for: .modelAnswer) != nil || !turn.turn.modelAnswerAudioLocalPath.dsTrimmed.isEmpty {
            Color.clear.frame(maxWidth: .infinity, minHeight: AudioPlayerBarMetrics.standardHeight, alignment: .leading)
        }
    }

    @ViewBuilder
    private func transcriptSection(for turn: PreparedSpeakingTurn) -> some View {
        if !turn.sentenceUnits.isEmpty {
            let scope = AnyHashable(turn.id)
            let defaultIndex = turn.firstExpandableSentenceIndex
            let expanded = expansionStore.expandedIndices(in: scope, defaultIndex: defaultIndex)
            let lastIdx = turn.sentenceUnits.last?.index

            VStack(alignment: .leading, spacing: DS.Space.s3) {
                ForEach(turn.sentenceUnits) { unit in
                    let isLast = unit.index == lastIdx
                    ReviewSentenceRow(
                        prepared: unit.display, isExpanded: unit.isExpandable && expanded.contains(unit.index),
                        isLast: isLast, dataEpoch: dataEpoch, clip: clipContext,
                        scrollCoordinateSpace: Self.scrollViewportSpace,
                        viewportHeight: hasUserScrolled ? scrollViewportHeight : 0,
                        hasUserScrolled: hasUserScrolled, readingFocusCoordinator: readingFocusCoordinator,
                        onToggle: {
                            guard unit.isExpandable else { return }
                            onDismissOverlaysForToggle()
                            expansionStore.toggle(unit.index, in: scope, defaultIndex: defaultIndex)
                        }
                    ) { _ in
                        SpeakingSentenceAnnotationsContent(
                            unit: unit, clipContext: clipContext,
                            focusCoordinator: readingFocusCoordinator, onToggleDirectClip: onToggleDirectClip
                        )
                    }
                    .equatable()
                    .id(Self.sentenceScrollId(turnId: turn.id, unitIndex: unit.index))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !turn.trimmedTranscript.isEmpty {
            ClippableText(turn.trimmedTranscript, style: .reading, clip: clipContext)
        } else if turn.audioAsset(for: .userAnswer) != nil || turn.turn.hasUserAudio {
            Text("原始录音已就绪，等待在 Antigravity 中转录与批改")
                .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                .lineSpacing(DS.Font.lineSpacingBodyMultiline).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func turnPointsSection(for turn: PreparedSpeakingTurn) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            Text("单题要点").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                if !turn.effectiveSummaryText.isEmpty { ClippableText(turn.effectiveSummaryText, tone: .secondary, clip: clipContext) }
                ForEach(Array(turn.mergedPointBullets.enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        Circle().fill(DS.Color.inkSecondary).frame(width: 4, height: 4)
                            .frame(width: DS.Space.s1, height: DS.Font.lh20, alignment: .center)
                        ClippableText(bullet, tone: .secondary, menuTitle: "整条", clip: clipContext)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct SpeakingCollapseAllButton: View {
        @ObservedObject var paneHoverState: ScrollReadingFocusCoordinator.PaneHoverState
        let readingFocusCoordinator: ScrollReadingFocusCoordinator
        let title: String
        let expandedCount: Int
        let onCollapseAll: () -> Void

        var body: some View {
            let showCollapseAll = expandedCount > 0 && (paneHoverState.isHovered || expandedCount > 1)
            DSTextButton(title, muted: true, tooltip: "收起全部", action: onCollapseAll)
                .obsControlId("speaking.collapse_all_sentences")
                .obsSkipAutoClick(true)
                .fixedSize()
                .intentReveal(isVisible: showCollapseAll, suppressedBy: readingFocusCoordinator, fadeOutDelay: 0.0)
        }
    }
}

private struct SpeakingTurnSwitcher: View {
    enum LayoutStyle { case automatic, tabs, compactStepper }

    let items: [SpeakingTurnNavItem]
    let groups: [SpeakingTurnNavGroup]
    let selectedTurnId: Int64
    var layoutStyle: LayoutStyle = .automatic
    let onSelectTurn: (Int64, String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var switcherNamespace

    private var currentIndex: Int { items.firstIndex(where: { $0.id == selectedTurnId }) ?? 0 }
    private var currentItem: SpeakingTurnNavItem? { items.isEmpty ? nil : items[min(max(0, currentIndex), items.count - 1)] }

    var body: some View {
        switch layoutStyle {
        case .automatic:
            ViewThatFits(in: .horizontal) {
                tabsRow
                compactStepper
            }
        case .tabs: tabsRow
        case .compactStepper: compactStepper
        }
    }

    private var selectedItemBinding: Binding<SpeakingTurnNavItem> {
        let fallback = currentItem ?? SpeakingTurnNavItem(
            id: selectedTurnId, part: 1, displayLabel: "",
            questionPreview: "", tooltipText: "", isUnrecorded: false, isRecordedButUngraded: false
        )
        return Binding(get: { currentItem ?? fallback }, set: { onSelectTurn($0.id, "tab") })
    }

    private var tabsRow: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            ForEach(groups) { group in
                FlatTabs(
                    items: group.items, selection: selectedItemBinding, spacing: DS.Space.s1,
                    namespace: switcherNamespace, indicatorID: "speaking-turn-tab-pill",
                    isItemDimmed: \.isUnrecorded, tooltip: \.tooltipText, title: \.displayLabel
                )
            }
        }
        .fixedSize()
        .animation(DS.Motion.tabIndicatorAnimation(reduceMotion: reduceMotion), value: selectedTurnId)
    }

    private var compactStepper: some View {
        func stepButton(_ icon: ReiconName, label: String, tooltip: String, delta: Int, trigger: String, controlId: String, disabled: Bool) -> some View {
            DSIconButton(icon, label: label, tooltip: tooltip, layout: .compactSlot, iconSize: .inline, isDisabled: disabled) {
                if items.indices.contains(currentIndex + delta) { onSelectTurn(items[currentIndex + delta].id, trigger) }
            }
            .obsControlId(controlId)
        }
        return HStack(alignment: .center, spacing: DS.Space.s2) {
            stepButton(.arrowLeft5, label: "上一题", tooltip: "上一题", delta: -1, trigger: "stepper_prev", controlId: "speaking.turn_stepper_prev", disabled: currentIndex <= 0)
            if let current = currentItem {
                DesktopMenuButton(
                    title: "\(current.displayLabel) / \(items.count)", chevron: .persistent, compactSlot: true,
                    debugId: "speaking-turn-stepper-menu", alignment: .trailing, tooltip: "切换题目"
                ) {
                    groups.map { group in
                        .group(id: "speaking-part-\(group.part)", items: group.items.map { item in
                            .item(
                                id: "speaking-turn-\(item.id)",
                                title: item.questionPreview.isEmpty ? item.displayLabel : "\(item.displayLabel)  \(item.questionPreview)",
                                trailingText: item.isUnrecorded ? "未录制" : (item.isRecordedButUngraded ? "待复盘" : nil),
                                isSelected: item.id == selectedTurnId, action: { onSelectTurn(item.id, "stepper_menu") }
                            )
                        })
                    }
                }
                .fixedSize()
            }
            stepButton(.arrowRight5, label: "下一题", tooltip: "下一题", delta: 1, trigger: "stepper_next", controlId: "speaking.turn_stepper_next", disabled: currentIndex >= items.count - 1)
        }
        .fixedSize()
    }
}

private struct SpeakingSentenceAnnotationsContent: View {
    let unit: SpeakingSentenceUnit
    let clipContext: ClippableTextContext
    let focusCoordinator: ScrollReadingFocusCoordinator
    let onToggleDirectClip: (String, String, String) -> Void

    var body: some View {
        let items = unit.detailedAnnotations.enumerated().map { offset, ann in
            let orig = ann.originalSlice.dsTrimmed
            let repl = ann.replacement.dsTrimmed
            let clippablePhrase = repl.isEmpty ? orig : repl
            return ReviewSentenceFixItem(
                id: "\(offset)|\(ann.id)", category: SpeakingDisplayFormatting.categoryDisplayName(for: ann.category),
                original: orig, replacement: repl, isHighlightOnly: repl.isEmpty && ann.category == .pronunciation,
                tip: ann.ipaOrTip.dsTrimmed, note: ann.note.dsTrimmed,
                canClip: clippablePhrase.count >= 2
            )
        }
        ReviewSentenceFixList(items: items, clipContext: clipContext, focusCoordinator: focusCoordinator) { item in
            let phrase = item.replacement.isEmpty ? item.original : item.replacement
            guard !phrase.isEmpty else { return }
            let parts = [item.tip, item.note].filter { !$0.isEmpty }
            let hint = !parts.isEmpty ? parts.joined(separator: "；")
                : ((!item.original.isEmpty && !item.replacement.isEmpty) ? "原表达：\(item.original)" : "")
            let source = item.replacement.isEmpty ? unit.text : unit.display.diffResult.correctedSentence
            let context = SpeakingUpgradePhrase.findTranscriptRange(of: phrase, in: source)
                .map { ReviewTextSpanSearch.enclosingSentence(for: $0, in: source, fallback: source) }
                ?? (source.isEmpty ? phrase : source)
            onToggleDirectClip(phrase, context, hint)
        }
    }
}

private struct SpeakingPromptInlineAudioTrigger: View {
    @ObservedObject var controller: SpeakingAudioPlaybackController
    let trackId: SpeakingAudioTrackID
    let localURL: URL
    let knownDuration: Double?

    var body: some View {
        let isPlaying = controller.isActiveTrack(trackId, localURL: localURL) && controller.base.isPlaying
        InlineAudioTrigger(
            wholeSecondState: controller.base.wholeSecondState,
            totalDuration: controller.effectiveDuration(for: trackId, localURL: localURL, knownDuration: knownDuration),
            size: .compact, icon: .volumeHigh, isReady: true, isPlaying: isPlaying,
            help: isPlaying ? "暂停题目原音" : "播放题目原音",
            action: { controller.togglePlayPause(trackId: trackId, localURL: localURL, knownDuration: knownDuration) }
        )
    }
}
