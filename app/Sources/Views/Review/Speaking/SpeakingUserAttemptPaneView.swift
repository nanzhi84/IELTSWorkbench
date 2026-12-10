import AppKit
import IELTSData
import SwiftUI

struct SpeakingUserAttemptPaneView: View {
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
    let onSelectTurn: (Int64) -> Void
    let onDismissOverlaysForToggle: () -> Void
    let onPromptSlotHeightChanged: (CGFloat) -> Void
    let onClipDirectPhrase: (String, String, String, CGRect) -> Void
    let onScrollDismissOverlay: () -> Void

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @StateObject private var readingFocusCoordinator = ScrollReadingFocusCoordinator()
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var hasUserScrolled = false
    @State private var isPaneHovered = false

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
        .reviewPaneHover(isSurfaceActive: isSurfaceActive, isHovered: $isPaneHovered)
        .onChange(of: sessionId) { _, _ in resetScrollFocus() }
        .onChange(of: activeTurn?.id) { _, _ in resetScrollFocus() }
    }

    private func resetScrollFocus() {
        hasUserScrolled = false
        readingFocusCoordinator.reset()
    }

    private func turnContentStream(for turn: PreparedSpeakingTurn) -> some View {
        let hasUserAudio = turn.audioAsset(for: .userAnswer) != nil || turn.turn.hasUserAudio
        let showAudioRow = hasUserAudio || turn.isUnrecorded || turn.audioAsset(for: .modelAnswer) != nil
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
        let expandedCount = expansionStore.expandedCount(in: scope, defaultIndex: defaultIndex)
        let showCollapseAll = expandedCount > 0 && !readingFocusCoordinator.isScrolling && (isPaneHovered || expandedCount > 1)

        func variant(_ title: String, _ gap: CGFloat, _ style: SpeakingTurnSwitcher.LayoutStyle) -> some View {
            HStack(alignment: .center, spacing: 0) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text("我的作答").font(DS.Font.title).foregroundStyle(DS.Color.ink).fixedSize()
                    if hasExpandable {
                        DSTextButton(title, muted: true, tooltip: "收起全部 Esc") {
                            onDismissOverlaysForToggle()
                            expansionStore.collapseAll(in: scope, defaultIndex: defaultIndex)
                        }
                        .fixedSize()
                        .intentReveal(isVisible: showCollapseAll, fadeOutDelay: 0.0)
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
                        let cleaned = Self.cleanCueBulletLine(line)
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
        } else if turn.audioAsset(for: .modelAnswer) != nil {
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
                            focusCoordinator: readingFocusCoordinator, onClipDirectPhrase: onClipDirectPhrase
                        )
                    }
                    .equatable()
                    .id(Self.sentenceScrollId(turnId: turn.id, unitIndex: unit.index))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !turn.trimmedTranscript.isEmpty {
            let contentKey = AnyHashable(SpeakingTranscriptContentKey(
                turnId: turn.id, transcript: turn.trimmedTranscript, spans: turn.transcriptHighlightSpans
            ))
            ReviewClipSelectableText(
                source: .lazyAttributed(contentKey, { Self.makeLegacyTranscriptAttributedString(for: turn) }),
                wholeUnitMenuTitle: "整段", clip: clipContext
            )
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

    private static func cleanCueBulletLine(_ rawLine: String) -> String {
        for prefix in ["- ", "• ", "* ", "· "] where rawLine.hasPrefix(prefix) {
            return String(rawLine.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return rawLine
    }

    private static func makeLegacyTranscriptAttributedString(for turn: PreparedSpeakingTurn) -> NSAttributedString {
        let result = NSMutableAttributedString(string: turn.trimmedTranscript, attributes: [
            .font: DS.Font.nsReading, .foregroundColor: DS.Color.nsInk,
            .paragraphStyle: ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingReading),
        ])
        for span in turn.transcriptHighlightSpans where GlyphHighlightGeometry.isValidRange(span, inLength: result.length) {
            result.addAttribute(.reviewNeutralHighlight, value: true, range: span)
        }
        return result
    }
}

private struct SpeakingTurnSwitcher: View {
    enum LayoutStyle { case automatic, tabs, compactStepper }

    let items: [SpeakingTurnNavItem]
    let groups: [SpeakingTurnNavGroup]
    let selectedTurnId: Int64
    var layoutStyle: LayoutStyle = .automatic
    let onSelectTurn: (Int64) -> Void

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
            id: selectedTurnId, part: 1, globalIndex: 0, displayLabel: "",
            questionPreview: "", tooltipText: "", isUnrecorded: false, isRecordedButUngraded: false
        )
        return Binding(get: { currentItem ?? fallback }, set: { onSelectTurn($0.id) })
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
        HStack(alignment: .center, spacing: DS.Space.s2) {
            DSIconButton(
                .arrowLeft5, label: "上一题", tooltip: "上一题 ←",
                layout: .compactSlot, iconSize: .inline, isDisabled: currentIndex <= 0
            ) { if items.indices.contains(currentIndex - 1) { onSelectTurn(items[currentIndex - 1].id) } }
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
                                isSelected: item.id == selectedTurnId, action: { onSelectTurn(item.id) }
                            )
                        })
                    }
                }
                .fixedSize()
            }
            DSIconButton(
                .arrowRight5, label: "下一题", tooltip: "下一题 →",
                layout: .compactSlot, iconSize: .inline, isDisabled: currentIndex >= items.count - 1
            ) { if items.indices.contains(currentIndex + 1) { onSelectTurn(items[currentIndex + 1].id) } }
        }
        .fixedSize()
    }
}

private struct SpeakingSentenceAnnotationsContent: View {
    let unit: SpeakingSentenceUnit
    let clipContext: ClippableTextContext
    let focusCoordinator: ScrollReadingFocusCoordinator
    let onClipDirectPhrase: (String, String, String, CGRect) -> Void

    private struct Entry {
        let item: ReviewSentenceFixItem
        let phrase: String
        let useCorrected: Bool
        let noteHint: String
    }

    var body: some View {
        let entries: [Entry] = unit.detailedAnnotations.enumerated().map { offset, ann in
            let orig = ann.originalSlice.trimmedReviewText
            let repl = ann.replacement.trimmedReviewText
            let ipa = ann.ipaOrTip.trimmedReviewText
            let note = ann.note.trimmedReviewText
            let clippablePhrase = !repl.isEmpty ? repl : orig
            let parts = [ipa, note].filter { !$0.isEmpty }
            let hint = !parts.isEmpty ? parts.joined(separator: "；") : ((!orig.isEmpty && !repl.isEmpty) ? "原表达：\(orig)" : "")
            return Entry(
                item: ReviewSentenceFixItem(
                    id: "\(offset)|\(ann.id)", category: SpeakingDisplayFormatting.categoryDisplayName(for: ann.category),
                    original: orig, replacement: repl, isHighlightOnly: repl.isEmpty && ann.category == .pronunciation,
                    tip: ipa, note: note, canClip: clippablePhrase.count >= 2
                ),
                phrase: clippablePhrase, useCorrected: !repl.isEmpty, noteHint: hint
            )
        }
        let byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0) })

        ReviewSentenceFixList(items: entries.map(\.item), clipContext: clipContext, focusCoordinator: focusCoordinator) { item in
            guard let entry = byId[item.id], !entry.phrase.isEmpty else { return }
            let source = entry.useCorrected ? unit.diffResult.correctedTranscript : unit.text
            let context = SpeakingUpgradePhrase.findTranscriptRange(of: entry.phrase, in: source)
                .map { ReviewTextSpanSearch.enclosingSentence(for: $0, in: source, fallback: source) }
                ?? (source.isEmpty ? entry.phrase : source)
            let anchor = ReviewClickAnchorResolver.resolveClickAnchorRect(in: clipContext.overlayAnchorRef)
            onClipDirectPhrase(entry.phrase, context, entry.noteHint, anchor)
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
