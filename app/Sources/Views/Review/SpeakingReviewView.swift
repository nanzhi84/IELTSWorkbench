import AppKit
import IELTSData
import SwiftUI

struct SpeakingReviewView: View {
    private static let autoplayTrackMap: [String: SpeakingAudioTrackKind] = [
        "user": .userAnswer, "user_answer": .userAnswer, "useranswer": .userAnswer,
        "model": .modelAnswer, "model_answer": .modelAnswer, "modelanswer": .modelAnswer, "question": .question,
    ]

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
            if resolvedReview(for: session) != nil { return [] }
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
    let rightTabStore: SubjectiveReviewRightTabStore
    var observabilityRecorder: ObservabilityRecorder? = nil
    var onDataChanged: (() -> Void)? = nil
    var onClipSaved: (() -> Void)? = nil
    var onShowNotice: ((String, DSStatusPill.Kind) -> Void)? = nil

    @StateObject private var promptMirrorBox = UnobservedBox(SpeakingPromptMirrorStore())
    @StateObject private var audioController = SpeakingAudioPlaybackController()
    @StateObject private var expansionBox = UnobservedBox(ReviewSentenceExpansionStore())
    @StateObject private var clipHost = ReviewMultiPaneClipCoordinator<ClipPane>(paneBoxes: [
        (.left, SelectionClipHostBox()), (.right, SelectionClipHostBox()),
    ])

    @StateObject private var loadGate = ReviewTaskGate()
    @State private var loaded = LoadedSessionState()
    @State private var sessionDataEpoch = 0
    @State private var clipState = ReviewClipState()
    @State private var selectedTurnId: Int64?
    @State private var turnTopScrollToken = UUID()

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
        AnyHashable(SubjectivePaneVersion(
            recordId: activeSession.id, epoch: UInt64(bitPattern: Int64(sessionDataEpoch)),
            sourceTest: sessionTitle, sourceUrl: "", clippedMatcherId: matcherId, isActive: isActive,
            isLoading: isInitialLoadPending, statusRaw: status?.rawValue ?? "",
            selectedItemId: activeTurn?.id, scrollToken: turnTopScrollToken
        ))
    }

    var body: some View {
        let sessionTitle = session.map(ReviewRecordHierarchy.speakingClipSourceTest(for:)) ?? ""
        let matcherId = ObjectIdentifier(ClippedTextMatcher.shared(for: clipState.texts))

        SubjectiveReviewSplitShell(
            record: session, ratioStorageKey: "ielts.review.splitRatio.speaking",
            emptyMessage: "暂无口语复盘记录，完成口语练习后将自动同步",
            isActive: isActive, isKeyDownActive: isKeyboardNavEnabled,
            leftVersion: { paneVersion(for: $0, status: nil, sessionTitle: sessionTitle, matcherId: matcherId) },
            rightVersion: { paneVersion(for: $0, status: $0.status, sessionTitle: sessionTitle, matcherId: matcherId) },
            rightTabStore: rightTabStore,
            onBeforeTabSwitch: { clipHost.dismissAll() },
            onKeyDown: handleSpeakingKeyDown
        ) { leftPane(for: $0, sessionTitle: sessionTitle) }
        right: { rightPane(for: $0, sessionTitle: sessionTitle) }
        overlay: { _ in EmptyView() }
        .onAppear {
            wireSpeakingObservability()
            requestLoadSessionState(dismissOverlay: false)
        }
        .onDisappear {
            audioController.cleanup()
            audioController.clearObservabilityCallbacks()
            rightTabStore.onTabSwitched = nil
            loadGate.cancel()
            clipHost.dismissAll()
            resetLoadedSessionState()
        }
        .onChange(of: isActive) { _, active in
            loadGate.handleActiveChange(
                isActive: active,
                onDeactivate: {
                    audioController.base.pause()
                    clipHost.dismissAll()
                },
                onFlushPending: loadSessionState
            )
        }
        .onChange(of: refreshToken) { _, _ in requestLoadSessionState(dismissOverlay: false) }
        .onChange(of: sessionReloadSignature) { oldSig, newSig in
            if oldSig?.id != newSig?.id {
                audioController.cleanup()
                wireSpeakingObservability()
                selectedTurnId = nil
                clipState.reset()
                LocalDictionaryPopoverPresenter.shared.dismiss()
                clipHost.clearAllLookups()
                rightTabStore.reset()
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

    private func wireSpeakingObservability() {
        let recorder = observabilityRecorder
        let sessionId = session?.id
        let turns = loaded.turns.turns
        rightTabStore.onTabSwitched = { from, to, trigger in
            guard trigger != "reset", let sessionId else { return }
            recorder?.recordUIEvent(
                type: .reviewAction, entityType: "speaking_session", entityId: "\(sessionId)",
                meta: ["skill": "speaking", "action": "right_tab_switch", "from": from.rawValue, "to": to.rawValue, "trigger": trigger]
            )
        }
        audioController.configureObservability(sessionId: sessionId, recorder: recorder) { turnId in
            turns.first(where: { $0.id == turnId })?.turn.part ?? 1
        }
    }

    private func clipHostPane<Content: View>(
        pane: ClipPane, sessionTitle: String, @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) -> some View {
        ReviewClipPaneHost(
            coordinator: clipHost, pane: pane,
            clipTargetContext: ReviewClipTargetContext(skill: .speaking, sourceTest: sessionTitle, sourceURL: ""),
            clippedTexts: clipState.texts,
            save: .standard(
                databaseManager: databaseManager, clipState: $clipState,
                observabilityRecorder: observabilityRecorder,
                onClipSaved: onClipSaved, onDataChanged: onDataChanged, onShowNotice: onShowNotice
            ),
            content: content
        )
        .background(DS.Color.canvas)
    }

    private func directClipHandler(in pane: ClipPane, title: String) -> (String, String, String, CGRect) -> Void {
        { phrase, ctx, hint, rect in
            clipHost.presentDirectPhrase(
                in: pane, phrase: phrase, contextSentence: ctx, noteHint: hint,
                skill: .speaking, sourceTest: title, anchorRect: rect
            )
        }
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
                onClipDirectPhrase: directClipHandler(in: .left, title: sessionTitle),
                onScrollDismissOverlay: { clipHost.clipController(for: .left).dismiss() }
            )
            .equatable()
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
                rightTabStore: rightTabStore, promptMirrorStore: promptMirrorStore,
                topScrollToken: turnTopScrollToken, audioController: audioController,
                clipContext: clipContext,
                onClipUpgrade: { presentUpgradeClip(upgrade: $0, sessionTitle: sessionTitle, anchorRect: $1) },
                onClipDirectPhrase: directClipHandler(in: .right, title: sessionTitle),
                onScrollDismissOverlay: { clipHost.clipController(for: .right).dismiss() }
            )
            .equatable()
        }
    }

    private func selectTurn(_ targetTurnId: Int64) {
        guard selectedTurnId != targetTurnId, let target = loaded.turns.turns.first(where: { $0.id == targetTurnId }) else { return }
        let previousTurnId = selectedTurnId
        audioController.cleanup()
        clipHost.dismissAll()
        selectedTurnId = targetTurnId
        turnTopScrollToken = UUID()
        observabilityRecorder?.recordUIEvent(
            type: .reviewAction, entityType: "speaking_turn", entityId: "\(targetTurnId)",
            meta: [
                "skill": "speaking", "session_id": "\(session?.id ?? 0)", "action": "turn_switch",
                "from_turn_id": "\(previousTurnId ?? 0)", "to_turn_id": "\(targetTurnId)",
                "part": "\(target.turn.part)",
            ]
        )
    }

    private func handleSpeakingKeyDown(_ event: NSEvent) -> Bool {
        if WindowKeyDownMonitor.hasMarkedText() { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let blocked = clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasPinnedDraft
        if prefs.matchesCancel(event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window)),
           clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasActiveDraft
        {
            clipHost.dismissAll()
            return true
        }
        guard !blocked else { return false }
        if prefs.matches(.previousTurn, event: event) || prefs.matches(.nextTurn, event: event) {
            guard loaded.turns.turns.count > 1 else { return false }
            stepTurn(delta: prefs.matches(.nextTurn, event: event) ? 1 : -1)
            return true
        }
        if modifiers == .command {
            let chars = event.charactersIgnoringModifiers ?? ""
            let delta = (event.keyCode == 33 || chars == "[") ? -1 : ((event.keyCode == 30 || chars == "]") ? 1 : 0)
            if delta != 0 {
                stepTurn(delta: delta)
                return true
            }
        }
        guard let turn = activeTurn else { return false }
        return expansionStore.handleNavigationEvent(
            event, scope: AnyHashable(turn.id),
            expandableIndices: turn.sentenceUnits.filter(\.isExpandable).map(\.index),
            defaultIndex: turn.firstExpandableSentenceIndex, beforeStep: { clipHost.dismissAll() }
        )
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
        if !isActive && dismissOverlay { clipHost.dismissAll() }
        loadGate.deferOrRun(
            isActive: isActive, hasRecord: session != nil, flag: dismissOverlay,
            onClearEmpty: { resetLoadedSessionState() }, onRun: loadSessionState
        )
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
        let legacySourceTest = activeSession.topicTitle.dsTrimmed
        let db = databaseManager
        let attachmentStore = db.attachmentStore
        let recorder = observabilityRecorder

        loadGate.run(work: {
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let rawTurns = try db.fetchSpeakingTurns(sessionId: sessionId)
            let sessionTurns = await PreparedSpeakingTurn.buildSessionTurns(from: rawTurns, attachmentStore: attachmentStore)
            let review = SpeakingSessionReviewPayload.decode(from: reviewJSON)
            let summaryEntries = (review == nil && !summaryMd.dsTrimmed.isEmpty)
                ? ReviewFlatMarkdownCache.entries(for: summaryMd, style: .flatBody)
                : []
            let clippedTexts = Self.fetchSpeakingClippedTexts(db: db, sourceTest: sourceTest, legacySourceTest: legacySourceTest)
            ReviewPerfLog.recordRenderIfSlow(
                recorder: recorder, component: "speaking_build_session_turns", startNs: t0,
                meta: ["session_id": "\(sessionId)", "turns": "\(rawTurns.count)"]
            )
            return (sessionTurns, review, summaryEntries, clippedTexts)
        }) { result in
            guard session?.id == sessionId, !loadGate.deferIfInactive(isActive, flag: dismissOverlay) else { return }
            switch result {
            case .success(let payload):
                let sessionTurns = payload.0
                let isFirstLoad = loaded.loadedSessionId != sessionId
                loaded = LoadedSessionState(
                    loadedSessionId: sessionId, turns: sessionTurns, review: payload.1,
                    reviewSource: reviewJSON, summarySource: summaryMd, summaryEntries: payload.2
                )
                wireSpeakingObservability()
                sessionDataEpoch &+= 1
                clipState.replace(with: payload.3)

                let env = ProcessInfo.processInfo.environment
                let persistedTurn = !isFirstLoad ? selectedTurnId.flatMap { id in sessionTurns.turns.first { $0.id == id } } : nil
                let envTurn = env["IELTS_CAPTURE_SPEAKING_TURN_INDEX"]?.dsNonEmpty.flatMap(Int.init).flatMap {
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
                let autoplayKind = env["IELTS_CAPTURE_SPEAKING_AUTOPLAY"].flatMap {
                    Self.autoplayTrackMap[$0.dsTrimmed.lowercased()]
                }
                if let resolvedTurn, isFirstLoad, let autoplayKind, let asset = resolvedTurn.audioAsset(for: autoplayKind) {
                    audioController.playTrack(
                        SpeakingAudioTrackID(turnId: resolvedTurn.id, kind: autoplayKind),
                        localURL: asset.url, seekTo: 3.0
                    )
                }
                if let activeURL = audioController.base.loadedURL,
                   !sessionTurns.turns.contains(where: { $0.audioAssets.values.contains { $0.url == activeURL } }) {
                    audioController.cleanup()
                }
                if isFirstLoad {
                    if activeSession.status == .recorded && payload.1 == nil && payload.2.isEmpty {
                        observabilityRecorder?.recordEdgeState(
                            kind: .ungradedWaiting, screen: "review.speaking", detail: "speaking_recorded_ungraded",
                            extra: [
                                "session_id": "\(sessionId)",
                                "recorded_turns": "\(sessionTurns.recordedTurnCount)",
                                "total_turns": "\(sessionTurns.totalTurnCount)",
                            ]
                        )
                    }
                    let missingAudioTurns = sessionTurns.turns.reduce(into: 0) { count, t in
                        let missingUser = t.turn.hasUserAudio && t.audioAsset(for: .userAnswer) == nil
                        let missingModel = !t.turn.modelAnswerAudioLocalPath.dsTrimmed.isEmpty && t.audioAsset(for: .modelAnswer) == nil
                        if missingUser || missingModel { count += 1 }
                    }
                    if missingAudioTurns > 0 {
                        observabilityRecorder?.recordEdgeState(
                            kind: .mediaMissing, screen: "review.speaking", detail: "speaking_local_audio_missing",
                            extra: ["session_id": "\(sessionId)", "missing_count": "\(missingAudioTurns)"]
                        )
                    }
                }
            case .failure(let error):
                loaded.loadedSessionId = sessionId
                onShowNotice?("加载口语复盘失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private nonisolated static func fetchSpeakingClippedTexts(
        db: DatabaseManager, sourceTest: String, legacySourceTest: String
    ) -> [String] {
        let sources = (!legacySourceTest.isEmpty && legacySourceTest != sourceTest) ? [sourceTest, legacySourceTest] : [sourceTest]
        return ObjectiveReviewNavigation.collectUniqueTexts(sources.map { source in
            do {
                return try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: source)).clips.map(\.selectedText)
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.ui.warning("Speaking review failed to fetch study clips (\(source, privacy: .public)): \(detail, privacy: .public)")
                return []
            }
        })
    }

    private func presentUpgradeClip(upgrade: SpeakingUpgradePhrase, sessionTitle: String, anchorRect: CGRect) {
        let hint = upgrade.noteHint.dsTrimmed
        let orig = upgrade.original.dsTrimmed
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
