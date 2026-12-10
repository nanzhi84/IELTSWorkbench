import AppKit
import IELTSData
import SwiftUI

public struct SpeakingReviewView: View {
    private struct PaneVersion: Hashable {
        let sessionId: Int64
        let dataEpoch: Int
        let isLoadingInitial: Bool
        let selectedTurnId: Int64?
        let status: SpeakingStatus?
        let topScrollToken: UUID
        let sessionTitle: String
        let clippedMatcherId: ObjectIdentifier
        let isActive: Bool
    }

    private struct SessionReloadSignature: Equatable {
        let id: Int64
        let status: SpeakingStatus
        let reviewJSON: String
        let summaryMd: String
        let updatedAt: String
    }

    private struct LoadedSessionState {
        var loadedSessionId: Int64?
        var turns: PreparedSpeakingSessionTurns = .empty
        var review: SpeakingSessionReviewPayload?
        var reviewSource = ""
        var summarySource = ""
        var summaryEntries: [ReviewFlatMarkdownEntry] = []

        func resolvedReview(for session: SpeakingSession) -> SpeakingSessionReviewPayload? {
            reviewSource == session.reviewJSON ? review : session.decodedReview
        }

        func resolvedSummaryEntries(for session: SpeakingSession, isLoading: Bool) -> [ReviewFlatMarkdownEntry] {
            if summarySource == session.summaryMd { return summaryEntries }
            if let cached = ReviewFlatMarkdownCache.cachedEntries(for: session.summaryMd, style: .flatBody) { return cached }
            return isLoading ? [] : ReviewFlatMarkdownCache.entries(for: session.summaryMd, style: .flatBody)
        }
    }

    private enum ClipPane: Hashable { case left, right }

    let session: SpeakingSession?
    let databaseManager: DatabaseManager
    var refreshToken = 0
    var isActive = true
    var rightTabStore: SubjectiveReviewRightTabStore? = nil
    var onDataChanged: (() -> Void)? = nil
    var onClipSaved: (() -> Void)? = nil
    var onShowNotice: ((String, Bool) -> Void)? = nil

    @StateObject private var localRightTabBox = ReviewUnobservedBox(SubjectiveReviewRightTabStore())
    @StateObject private var promptMirrorBox = ReviewUnobservedBox(SpeakingPromptMirrorStore())
    @StateObject private var audioController = SpeakingAudioPlaybackController()
    @StateObject private var expansionBox = ReviewUnobservedBox(ReviewSentenceExpansionStore())
    @StateObject private var clipHost = ReviewMultiPaneClipCoordinator<ClipPane>(paneBoxes: [
        (.left, SelectionClipHostBox()), (.right, SelectionClipHostBox()),
    ])

    @StateObject private var loadGate = ReviewTaskGate()
    @State private var loaded = LoadedSessionState()
    @State private var sessionDataEpoch = 0
    @State private var clipState = ReviewClipState()
    @State private var selectedTurnId: Int64?
    @State private var turnTopScrollToken = UUID()
    @State private var pendingLoadDismissOverlay: Bool?

    private var activeRightTabStore: SubjectiveReviewRightTabStore { rightTabStore ?? localRightTabBox.value }
    private var promptMirrorStore: SpeakingPromptMirrorStore { promptMirrorBox.value }
    private var expansionStore: ReviewSentenceExpansionStore { expansionBox.value }

    private var sessionReloadSignature: SessionReloadSignature? {
        session.map {
            SessionReloadSignature(
                id: $0.id, status: $0.status, reviewJSON: $0.reviewJSON, summaryMd: $0.summaryMd, updatedAt: $0.updatedAt
            )
        }
    }

    private var activeTurn: PreparedSpeakingTurn? {
        guard !loaded.turns.turns.isEmpty else { return nil }
        return selectedTurnId.flatMap { id in loaded.turns.turns.first { $0.id == id } } ?? loaded.turns.turns.first
    }

    private var isInitialLoadPending: Bool { session.map { loaded.loadedSessionId != $0.id } ?? false }
    private var isKeyboardNavEnabled: Bool { isActive && session != nil && !loaded.turns.turns.isEmpty }

    private func paneVersion(
        for activeSession: SpeakingSession, status: SpeakingStatus?, sessionTitle: String, matcherId: ObjectIdentifier
    ) -> AnyHashable {
        AnyHashable(PaneVersion(
            sessionId: activeSession.id, dataEpoch: sessionDataEpoch, isLoadingInitial: isInitialLoadPending,
            selectedTurnId: activeTurn?.id, status: status, topScrollToken: turnTopScrollToken,
            sessionTitle: sessionTitle, clippedMatcherId: matcherId, isActive: isActive
        ))
    }

    public var body: some View {
        let sessionTitle = session.map(ReviewRecordHierarchy.speakingClipSourceTest(for:)) ?? ""
        let matcherId = ObjectIdentifier(ClippedTextMatcher.shared(for: clipState.texts))

        SubjectiveReviewSplitShell(
            record: session, ratioStorageKey: "ielts.review.splitRatio.speaking",
            isActive: isActive, isKeyDownActive: isKeyboardNavEnabled,
            leftVersion: { paneVersion(for: $0, status: nil, sessionTitle: sessionTitle, matcherId: matcherId) },
            rightVersion: { paneVersion(for: $0, status: $0.status, sessionTitle: sessionTitle, matcherId: matcherId) },
            rightTabStore: activeRightTabStore,
            onBeforeTabSwitch: { clipHost.dismissAll() },
            onKeyDown: handleSpeakingKeyDown
        ) { leftPane(for: $0, sessionTitle: sessionTitle) }
        right: { rightPane(for: $0, sessionTitle: sessionTitle) }
        overlay: { _ in EmptyView() }
        .onAppear { requestLoadSessionState(dismissOverlay: false) }
        .onDisappear {
            audioController.cleanup()
            loadGate.cancel()
            clipHost.dismissAll()
            resetLoadedSessionState()
        }
        .onChange(of: isActive) { _, active in
            if active {
                if let dismissOverlay = pendingLoadDismissOverlay {
                    pendingLoadDismissOverlay = nil
                    loadSessionState(dismissOverlay: dismissOverlay)
                }
            } else {
                audioController.base.pause()
                if loadGate.isRunning {
                    loadGate.cancel()
                    pendingLoadDismissOverlay = pendingLoadDismissOverlay ?? false
                }
                clipHost.dismissAll()
            }
        }
        .onChange(of: refreshToken) { _, _ in requestLoadSessionState(dismissOverlay: false) }
        .onChange(of: sessionReloadSignature) { oldSig, newSig in
            if oldSig?.id != newSig?.id {
                audioController.cleanup()
                selectedTurnId = nil
                clipState.reset()
                LocalDictionaryPopoverPresenter.shared.dismiss()
                clipHost.clearAllLookups()
                activeRightTabStore.reset()
                expansionStore.resetAll()
                promptMirrorStore.reset()
                loaded.loadedSessionId = nil
                loaded.turns = .empty
                requestLoadSessionState(dismissOverlay: true)
            } else {
                requestLoadSessionState(dismissOverlay: false)
            }
        }
    }

    private var clipSaveContext: ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $clipState,
            onClipSaved: onClipSaved, onDataChanged: onDataChanged, onShowNotice: onShowNotice
        )
    }

    private func clipHostPane<Content: View>(
        pane: ClipPane, sessionTitle: String, @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) -> some View {
        ReviewClipPaneHost(
            coordinator: clipHost, pane: pane,
            clipTargetContext: ReviewClipTargetContext(skill: .speaking, sourceTest: sessionTitle, sourceURL: ""),
            clippedTexts: clipState.texts, save: clipSaveContext, content: content
        )
        .background(DS.Color.canvas)
    }

    private func leftPane(for activeSession: SpeakingSession, sessionTitle: String) -> some View {
        let currentTurn = activeTurn
        return clipHostPane(pane: .left, sessionTitle: sessionTitle) { clipContext in
            SpeakingUserAttemptPaneView(
                sessionId: activeSession.id, dataEpoch: sessionDataEpoch, isLoadingInitial: isInitialLoadPending,
                activeTurn: currentTurn, navItems: loaded.turns.navItems, navGroups: loaded.turns.navGroups,
                expansionStore: expansionStore, topScrollToken: turnTopScrollToken, audioController: audioController,
                clipContext: clipContext, onSelectTurn: selectTurn,
                onDismissOverlaysForToggle: { clipHost.dismissAll() },
                onPromptSlotHeightChanged: { if let id = currentTurn?.id { promptMirrorStore.setHeight($0, for: id) } },
                onClipDirectPhrase: {
                    clipHost.presentDirectPhrase(
                        in: .left, phrase: $0, contextSentence: $1, noteHint: $2,
                        skill: .speaking, sourceTest: sessionTitle, anchorRect: $3
                    )
                },
                onScrollDismissOverlay: { clipHost.clipController(for: .left).dismiss() }
            )
        }
    }

    private func rightPane(for activeSession: SpeakingSession, sessionTitle: String) -> some View {
        clipHostPane(pane: .right, sessionTitle: sessionTitle) { clipContext in
            SpeakingModelAndDiagnosisPaneView(
                session: activeSession, dataEpoch: sessionDataEpoch, isLoadingInitial: isInitialLoadPending,
                activeTurn: activeTurn, recordedTurnCount: loaded.turns.recordedTurnCount,
                totalTurnCount: loaded.turns.totalTurnCount,
                structuredReview: loaded.resolvedReview(for: activeSession),
                summaryEntries: loaded.resolvedSummaryEntries(for: activeSession, isLoading: loadGate.isRunning),
                rightTabStore: activeRightTabStore, promptMirrorStore: promptMirrorStore,
                topScrollToken: turnTopScrollToken, audioController: audioController,
                clipContext: clipContext,
                onClipUpgrade: { presentUpgradeClip(upgrade: $0, sessionTitle: sessionTitle, anchorRect: $1) },
                onClipDirectPhrase: {
                    clipHost.presentDirectPhrase(
                        in: .right, phrase: $0, contextSentence: $1, noteHint: $2,
                        skill: .speaking, sourceTest: sessionTitle, anchorRect: $3
                    )
                },
                onScrollDismissOverlay: { clipHost.clipController(for: .right).dismiss() }
            )
        }
    }

    private func selectTurn(_ targetTurnId: Int64) {
        guard selectedTurnId != targetTurnId, loaded.turns.turns.contains(where: { $0.id == targetTurnId }) else { return }
        audioController.cleanup()
        clipHost.dismissAll()
        selectedTurnId = targetTurnId
        turnTopScrollToken = UUID()
    }

    private func handleSpeakingKeyDown(_ event: NSEvent) -> Bool {
        if WindowKeyDownMonitor.hasMarkedText() { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let blocked = clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasPinnedDraft
        if modifiers == .command {
            let chars = event.charactersIgnoringModifiers ?? ""
            let delta = (event.keyCode == 33 || chars == "[") ? -1 : ((event.keyCode == 30 || chars == "]") ? 1 : 0)
            guard !blocked, delta != 0 else { return false }
            stepTurn(delta: delta)
            return true
        }
        guard modifiers.isEmpty else { return false }
        if event.keyCode == 53 {
            if clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasActiveDraft {
                clipHost.dismissAll()
                return true
            }
            return activeTurn.map {
                expansionStore.collapseAll(in: AnyHashable($0.id), defaultIndex: $0.firstExpandableSentenceIndex)
            } ?? false
        }
        guard !blocked else { return false }
        if event.keyCode == 123 || event.keyCode == 124 {
            guard loaded.turns.turns.count > 1 else { return false }
            stepTurn(delta: event.keyCode == 124 ? 1 : -1)
            return true
        }
        guard (event.keyCode == 125 || event.keyCode == 126), let turn = activeTurn else { return false }
        let expandable = turn.sentenceUnits.filter(\.isExpandable).map(\.index)
        guard !expandable.isEmpty else { return false }
        clipHost.dismissAll()
        expansionStore.step(
            delta: event.keyCode == 125 ? 1 : -1, expandableIndices: expandable,
            in: AnyHashable(turn.id), defaultIndex: turn.firstExpandableSentenceIndex
        )
        return true
    }

    private func stepTurn(delta: Int) {
        let turns = loaded.turns.turns
        guard !turns.isEmpty else { return }
        let currentIdx = selectedTurnId.flatMap { id in turns.firstIndex { $0.id == id } } ?? 0
        let targetIdx = min(max(0, currentIdx + delta), turns.count - 1)
        if targetIdx != currentIdx { selectTurn(turns[targetIdx].id) }
    }

    private func resetLoadedSessionState(clearLookups: Bool = false) {
        loaded = LoadedSessionState()
        clipState.reset(clearTexts: true)
        selectedTurnId = nil
        if clearLookups { clipHost.clearAllLookups() }
        expansionStore.resetAll()
        promptMirrorStore.reset()
    }

    private func requestLoadSessionState(dismissOverlay: Bool) {
        guard isActive else {
            if dismissOverlay { clipHost.dismissAll() }
            if session == nil {
                resetLoadedSessionState()
                pendingLoadDismissOverlay = nil
            } else {
                pendingLoadDismissOverlay = (pendingLoadDismissOverlay ?? false) || dismissOverlay
            }
            return
        }
        pendingLoadDismissOverlay = nil
        loadSessionState(dismissOverlay: dismissOverlay)
    }

    private func loadSessionState(dismissOverlay: Bool) {
        if dismissOverlay { clipHost.dismissAll() }
        guard let activeSession = session else {
            loadGate.cancel()
            resetLoadedSessionState(clearLookups: true)
            return
        }
        let sessionId = activeSession.id
        let summaryMd = activeSession.summaryMd
        let reviewJSON = activeSession.reviewJSON
        let sourceTest = ReviewRecordHierarchy.speakingClipSourceTest(for: activeSession)
        let legacySourceTest = activeSession.topicTitle.trimmedReviewText
        let db = databaseManager
        let attachmentStore = db.attachmentStore

        loadGate.run(work: {
            let rawTurns = try db.fetchSpeakingTurns(sessionId: sessionId)
            let sessionTurns = await PreparedSpeakingTurn.buildSessionTurns(from: rawTurns, attachmentStore: attachmentStore)
            return (
                sessionTurns,
                SpeakingSessionReviewPayload.decode(from: reviewJSON),
                ReviewFlatMarkdownCache.entries(for: summaryMd, style: .flatBody),
                Self.fetchSpeakingClippedTexts(db: db, sourceTest: sourceTest, legacySourceTest: legacySourceTest)
            )
        }) { result in
            guard session?.id == sessionId else { return }
            guard isActive else {
                pendingLoadDismissOverlay = (pendingLoadDismissOverlay ?? false) || dismissOverlay
                return
            }
            switch result {
            case .success(let payload):
                let sessionTurns = payload.0
                let isFirstLoad = loaded.loadedSessionId != sessionId
                loaded = LoadedSessionState(
                    loadedSessionId: sessionId, turns: sessionTurns, review: payload.1,
                    reviewSource: reviewJSON, summarySource: summaryMd, summaryEntries: payload.2
                )
                sessionDataEpoch &+= 1
                clipState.replace(with: payload.3)

                let env = ProcessInfo.processInfo.environment
                let persistedTurn = !isFirstLoad ? selectedTurnId.flatMap { id in sessionTurns.turns.first { $0.id == id } } : nil
                let envTurn = env["IELTS_CAPTURE_SPEAKING_TURN_INDEX"]?.trimmedReviewText.nonEmptyReview.flatMap(Int.init).flatMap {
                    sessionTurns.turns.isEmpty ? nil : sessionTurns.turns[min(max(0, $0), sessionTurns.turns.count - 1)]
                }
                let resolvedTurn = persistedTurn ?? envTurn ?? sessionTurns.turns.first
                selectedTurnId = resolvedTurn?.id

                for turn in sessionTurns.turns {
                    expansionStore.reconcile(
                        in: AnyHashable(turn.id),
                        validExpandableIndices: turn.sentenceUnits.filter(\.isExpandable).map(\.index),
                        defaultIndex: turn.firstExpandableSentenceIndex
                    )
                }
                let autoplayMap: [String: SpeakingAudioTrackKind] = [
                    "user": .userAnswer, "user_answer": .userAnswer, "useranswer": .userAnswer,
                    "model": .modelAnswer, "model_answer": .modelAnswer, "modelanswer": .modelAnswer, "question": .question,
                ]
                let autoplayKind = env["IELTS_CAPTURE_SPEAKING_AUTOPLAY"].flatMap { autoplayMap[$0.trimmedReviewText.lowercased()] }
                if let resolvedTurn, isFirstLoad, let autoplayKind, let asset = resolvedTurn.audioAsset(for: autoplayKind) {
                    audioController.playTrack(
                        SpeakingAudioTrackID(turnId: resolvedTurn.id, kind: autoplayKind),
                        localURL: asset.url, seekTo: 3.0, knownDuration: asset.duration
                    )
                }
                if let activeURL = audioController.base.loadedURL,
                   !sessionTurns.turns.contains(where: { $0.audioAssets.values.contains { $0.url == activeURL } }) {
                    audioController.cleanup()
                }
            case .failure(let error):
                loaded.loadedSessionId = sessionId
                onShowNotice?("加载口语复盘失败：\(error.localizedDescription)", true)
            }
        }
    }

    private nonisolated static func fetchSpeakingClippedTexts(
        db: DatabaseManager, sourceTest: String, legacySourceTest: String
    ) -> [String] {
        let sources = (!legacySourceTest.isEmpty && legacySourceTest != sourceTest) ? [sourceTest, legacySourceTest] : [sourceTest]
        return ObjectiveReviewNavigation.collectUniqueTexts(sources.map { source in
            (try? db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: source)).clips.map(\.selectedText)) ?? []
        })
    }

    private func presentUpgradeClip(upgrade: SpeakingUpgradePhrase, sessionTitle: String, anchorRect: CGRect) {
        let hint = upgrade.noteHint.trimmedReviewText
        let orig = upgrade.original.trimmedReviewText
        clipHost.presentDirectPhrase(
            in: .right, phrase: upgrade.upgraded, contextSentence: upgrade.upgradedContextSentence,
            noteHint: !hint.isEmpty ? hint : (orig.isEmpty ? "" : "原表达：\(orig)"),
            skill: .speaking, sourceTest: sessionTitle, anchorRect: anchorRect
        )
    }
}

@MainActor
final class SpeakingPromptMirrorStore: ObservableObject {
    @Published private(set) var heightByTurnId: [Int64: CGFloat] = [:]

    func height(for turnId: Int64) -> CGFloat { heightByTurnId[turnId] ?? 0 }

    func setHeight(_ nextHeight: CGFloat, for turnId: Int64) {
        guard nextHeight.isFinite, nextHeight >= 0 else { return }
        let rounded = nextHeight.rounded()
        if let existing = heightByTurnId[turnId], abs(existing - rounded) < 1 { return }
        heightByTurnId[turnId] = rounded
    }

    func reset() { if !heightByTurnId.isEmpty { heightByTurnId.removeAll(keepingCapacity: false) } }
}
