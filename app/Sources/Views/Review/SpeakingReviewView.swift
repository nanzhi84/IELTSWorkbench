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
        let topicTitle: String
        let partScope: String
        let reviewJSON: String
        let bandOverall: Double?
    }

    private struct LoadedSessionState {
        var loadedSessionId: Int64?
        var turns: PreparedSpeakingSessionTurns = .empty
        var review: SpeakingSessionReviewPayload?
        var reviewSource = ""
        var audioTakeIdByTrack: [SpeakingAudioTrackID: Int64] = [:]

        func resolvedReview(for session: SpeakingSession) -> SpeakingSessionReviewPayload? {
            reviewSource == session.reviewJSON ? review : session.decodedReview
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
    var onClipRemoved: (() -> Void)? = nil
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
                id: $0.id, status: $0.status, topicTitle: $0.topicTitle, partScope: $0.partScope,
                reviewJSON: $0.reviewJSON, bandOverall: $0.bandOverall
            )
        }
    }

    private var activeTurn: PreparedSpeakingTurn? {
        guard !loaded.turns.turns.isEmpty else { return nil }
        return selectedTurnId.flatMap { id in loaded.turns.turns.first { $0.id == id } } ?? loaded.turns.turns.first
    }

    private var isInitialLoadPending: Bool { session.map { loaded.loadedSessionId != $0.id } ?? false }
    private var isKeyboardNavEnabled: Bool { isActive && session != nil && !loaded.turns.turns.isEmpty }

    private var speakingEntityContext: [String: String] {
        var ctx: [String: String] = ["skill": "speaking"]
        if let sid = session?.id { ctx["speaking_session_id"] = "\(sid)" }
        if let tid = activeTurn?.id {
            ctx["turn_id"] = "\(tid)"
            ctx["speaking_turn_id"] = "\(tid)"
        }
        return ctx
    }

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
        .obsScreen("review.speaking")
        .obsEntityContext(speakingEntityContext)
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
                    audioController.base.pause(trigger: "lifecycle", endReason: "tab_inactive")
                    clipHost.dismissAll()
                },
                onFlushPending: loadSessionState
            )
        }
        .onChange(of: refreshToken) { _, _ in requestLoadSessionState(dismissOverlay: false) }
        .onChange(of: sessionReloadSignature) { oldSig, newSig in
            if oldSig?.id != newSig?.id {
                audioController.cleanup(endReason: "session_switch")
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
                loaded.audioTakeIdByTrack = [:]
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
        let takeIds = loaded.audioTakeIdByTrack
        rightTabStore.onTabSwitched = { from, to, trigger in
            guard trigger != "reset", let sessionId else { return }
            recorder?.recordUIEvent(
                type: .reviewAction, entityType: "speaking_session", entityId: "\(sessionId)",
                meta: [
                    "skill": "speaking", "speaking_session_id": "\(sessionId)",
                    "action": "right_tab_switch", "from": from.rawValue, "to": to.rawValue, "trigger": trigger,
                ]
            )
        }
        audioController.configureObservability(
            sessionId: sessionId,
            recorder: recorder,
            turnPartResolver: { turnId in
                turns.first(where: { $0.id == turnId })?.turn.part ?? 1
            },
            audioPathResolver: { trackId in
                guard let turn = turns.first(where: { $0.id == trackId.turnId })?.turn else { return nil }
                switch trackId.kind {
                case .question: return turn.questionAudioLocalPath
                case .userAnswer: return turn.userAudioLocalPath
                case .modelAnswer: return turn.modelAnswerAudioLocalPath
                }
            },
            audioTakeIdResolver: { trackId in
                takeIds[trackId]
            }
        )
    }

    private func clipSaveContext(sessionTitle: String) -> ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $clipState,
            deleteScope: .source(skill: .speaking, sourceTest: sessionTitle),
            observabilityRecorder: observabilityRecorder,
            onClipSaved: onClipSaved, onClipRemoved: onClipRemoved,
            onDataChanged: onDataChanged, onShowNotice: onShowNotice
        )
    }

    private func clipHostPane<Content: View>(
        pane: ClipPane, sessionTitle: String, @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) -> some View {
        ReviewClipPaneHost(
            coordinator: clipHost, pane: pane,
            clipTargetContext: ReviewClipTargetContext(skill: .speaking, sourceTest: sessionTitle, sourceURL: ""),
            clippedTexts: clipState.texts,
            save: clipSaveContext(sessionTitle: sessionTitle),
            content: content
        )
        .background(DS.Color.canvas)
    }

    private func directToggleHandler(in pane: ClipPane, title: String) -> (String, String, String) -> Void {
        let saveCtx = clipSaveContext(sessionTitle: title)
        return { phrase, ctx, hint in
            clipHost.toggleDirectPhrase(
                in: pane, phrase: phrase, contextSentence: ctx, noteHint: hint,
                skill: .speaking, sourceTest: title, save: saveCtx, trigger: "bookmark"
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
                clipContext: clipContext, onSelectTurn: { selectTurn($0, trigger: $1) },
                onDismissOverlaysForToggle: { clipHost.dismissAll() },
                onPromptSlotHeightChanged: { if let id = currentTurn?.id { promptMirrorStore.setHeight($0, for: id) } },
                onToggleDirectClip: directToggleHandler(in: .left, title: sessionTitle),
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
                rightTabStore: rightTabStore, promptMirrorStore: promptMirrorStore,
                topScrollToken: turnTopScrollToken, audioController: audioController,
                clipContext: clipContext,
                onToggleUpgradeClip: { toggleUpgradeClip(upgrade: $0, sessionTitle: sessionTitle) },
                onToggleDirectClip: directToggleHandler(in: .right, title: sessionTitle),
                onScrollDismissOverlay: { clipHost.clipController(for: .right).dismiss() }
            )
            .equatable()
        }
    }

    private func selectTurn(_ targetTurnId: Int64, trigger: String = "tab") {
        guard selectedTurnId != targetTurnId, let target = loaded.turns.turns.first(where: { $0.id == targetTurnId }) else { return }
        let previousTurnId = selectedTurnId
        audioController.cleanup(endReason: "turn_switch")
        clipHost.dismissAll()
        selectedTurnId = targetTurnId
        turnTopScrollToken = UUID()
        observabilityRecorder?.recordUIEvent(
            type: .reviewAction, entityType: "speaking_turn", entityId: "\(targetTurnId)",
            meta: [
                "skill": "speaking", "speaking_session_id": "\(session?.id ?? 0)", "action": "turn_switch",
                "from_turn_id": "\(previousTurnId ?? 0)", "to_turn_id": "\(targetTurnId)",
                "part": "\(target.turn.part)", "trigger": trigger,
            ],
            surface: "review.speaking", controlId: "speaking.turn_switch.\(trigger)"
        )
    }

    private func handleSpeakingKeyDown(_ event: NSEvent) -> Bool {
        if WindowKeyDownMonitor.hasMarkedText() { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isTextFocused = WindowKeyDownMonitor.isTextInputFocused(in: event.window)
        let blocked = clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasPinnedDraft
        if prefs.matchesCancel(event, isTextInputFocused: isTextFocused),
           clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasActiveDraft
        {
            clipHost.dismissAll()
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "speaking.dismiss_overlay", surface: "review.speaking",
                event: event, meta: speakingEntityContext
            )
            return true
        }
        guard !blocked else { return false }
        if prefs.matches(.previousTurn, event: event) || prefs.matches(.nextTurn, event: event) {
            guard loaded.turns.turns.count > 1 else { return false }
            let isNext = prefs.matches(.nextTurn, event: event)
            stepTurn(delta: isNext ? 1 : -1, trigger: "hotkey")
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: isNext ? "speaking.next_turn" : "speaking.previous_turn",
                surface: "review.speaking", event: event, meta: speakingEntityContext
            )
            return true
        }
        if modifiers == .command {
            let chars = event.charactersIgnoringModifiers ?? ""
            let delta = (event.keyCode == 33 || chars == "[") ? -1 : ((event.keyCode == 30 || chars == "]") ? 1 : 0)
            if delta != 0 {
                stepTurn(delta: delta, trigger: "hotkey")
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: delta > 0 ? "speaking.next_turn" : "speaking.previous_turn",
                    surface: "review.speaking", event: event, meta: speakingEntityContext
                )
                return true
            }
        }
        if !isTextFocused && prefs.matches(.toggleAudioPlayPause, event: event) {
            if audioController.activeTrackId != nil && (audioController.base.isReady || audioController.base.isLoading) {
                audioController.base.togglePlayPause(trigger: "hotkey")
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "speaking.audio_toggle_play_pause",
                    surface: "review.speaking", event: event, meta: speakingEntityContext
                )
                return true
            }
            if let turn = activeTurn {
                let targetPair: (SpeakingAudioTrackKind, SpeakingAudioAsset)? =
                    turn.audioAsset(for: .userAnswer).map { (.userAnswer, $0) }
                    ?? turn.audioAsset(for: .modelAnswer).map { (.modelAnswer, $0) }
                if let (kind, asset) = targetPair {
                    audioController.togglePlayPause(
                        trackId: SpeakingAudioTrackID(turnId: turn.id, kind: kind),
                        localURL: asset.url, knownDuration: asset.duration, trigger: "hotkey"
                    )
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "speaking.audio_toggle_play_pause",
                        surface: "review.speaking", event: event, meta: speakingEntityContext
                    )
                    return true
                }
            }
        }
        guard let turn = activeTurn else { return false }
        let scope = AnyHashable(turn.id)
        return expansionStore.handleNavigationEvent(
            event, scope: scope,
            expandableIndices: turn.sentenceUnits.filter(\.isExpandable).map(\.index),
            defaultIndex: turn.firstExpandableSentenceIndex, beforeStep: { clipHost.dismissAll() },
            surface: "review.speaking", entityMeta: speakingEntityContext
        )
    }

    private func stepTurn(delta: Int, trigger: String = "hotkey") {
        let turns = loaded.turns.turns
        guard !turns.isEmpty else { return }
        let currentIdx = selectedTurnId.flatMap { id in turns.firstIndex { $0.id == id } } ?? 0
        let targetIdx = min(max(0, currentIdx + delta), turns.count - 1)
        if targetIdx != currentIdx { selectTurn(turns[targetIdx].id, trigger: trigger) }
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
        let reviewJSON = activeSession.reviewJSON
        let rawTopicTitle = activeSession.topicTitle.dsTrimmed
        let sourceTest = ReviewRecordHierarchy.speakingClipSourceTest(for: activeSession)
        let db = databaseManager
        let attachmentStore = db.attachmentStore
        let recorder = observabilityRecorder

        loadGate.run(work: {
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let rawTurns = try db.fetchSpeakingTurns(sessionId: sessionId)
            let sessionTurns = await PreparedSpeakingTurn.buildSessionTurns(from: rawTurns, attachmentStore: attachmentStore)
            let review = SpeakingSessionReviewPayload.decode(from: reviewJSON)
            let clippedTexts = Self.fetchSpeakingClippedTexts(db: db, sourceTest: sourceTest, fallbackTitle: rawTopicTitle)
            let activeTakes = SpeakingReviewAudioTakeLoader.loadActiveSpeakingAudioTakes(
                db: db, sessionId: sessionId, observabilityRecorder: recorder
            )
            var takeIdByTrack: [SpeakingAudioTrackID: Int64] = [:]
            for take in activeTakes where take.review_drill_id == nil {
                let kind: SpeakingAudioTrackKind = take.source_kind == "model_answer_audio" ? .modelAnswer : .userAnswer
                let key = SpeakingAudioTrackID(turnId: take.speaking_turn_id, kind: kind)
                if takeIdByTrack[key] == nil { takeIdByTrack[key] = take.id }
            }
            ReviewPerfLog.recordRenderIfSlow(
                recorder: recorder, component: "speaking_build_session_turns", startNs: t0,
                meta: ["speaking_session_id": "\(sessionId)", "turns": "\(rawTurns.count)"]
            )
            return (sessionTurns, review, clippedTexts, takeIdByTrack)
        }) { result in
            guard session?.id == sessionId, !loadGate.deferIfInactive(isActive, flag: dismissOverlay) else { return }
            switch result {
            case .success(let payload):
                let sessionTurns = payload.0
                let isFirstLoad = loaded.loadedSessionId != sessionId
                loaded = LoadedSessionState(
                    loadedSessionId: sessionId, turns: sessionTurns, review: payload.1,
                    reviewSource: reviewJSON, audioTakeIdByTrack: payload.3
                )
                wireSpeakingObservability()
                sessionDataEpoch &+= 1
                clipState.replace(with: payload.2)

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
                        localURL: asset.url, seekTo: 3.0, knownDuration: asset.duration, trigger: "autoplay"
                    )
                }
                if let activeURL = audioController.base.loadedURL,
                   !sessionTurns.turns.contains(where: { $0.audioAssets.values.contains { $0.url == activeURL } }) {
                    audioController.cleanup(endReason: "audio_removed")
                }
                if isFirstLoad {
                    if activeSession.status == .recorded && payload.1 == nil {
                        observabilityRecorder?.recordEdgeState(
                            kind: .ungradedWaiting, screen: "review.speaking", detail: "speaking_recorded_ungraded",
                            extra: [
                                "speaking_session_id": "\(sessionId)",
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
                            extra: ["speaking_session_id": "\(sessionId)", "missing_count": "\(missingAudioTurns)"]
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
        db: DatabaseManager, sourceTest: String, fallbackTitle: String = ""
    ) -> [String] {
        do {
            var lists: [[String]] = [
                try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: sourceTest)).clips.map(\.selectedText),
            ]
            let extraTitle = fallbackTitle.dsTrimmed
            if !extraTitle.isEmpty && extraTitle != sourceTest {
                lists.append(
                    try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: extraTitle)).clips.map(\.selectedText)
                )
            }
            return ObjectiveReviewNavigation.collectUniqueTexts(lists)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.ui.warning("Speaking review failed to fetch study clips (\(sourceTest, privacy: .public)): \(detail, privacy: .public)")
            return []
        }
    }

    private func toggleUpgradeClip(upgrade: SpeakingUpgradePhrase, sessionTitle: String) {
        let hint = upgrade.noteHint.dsTrimmed
        let orig = upgrade.original.dsTrimmed
        clipHost.toggleDirectPhrase(
            in: .right, phrase: upgrade.upgraded, contextSentence: upgrade.upgradedContextSentence,
            noteHint: !hint.isEmpty ? hint : (orig.isEmpty ? "" : "原表达：\(orig)"),
            skill: .speaking, sourceTest: sessionTitle,
            save: clipSaveContext(sessionTitle: sessionTitle), trigger: "upgrade_bookmark"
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

public enum SpeakingReviewAudioTakeLoader {
    public nonisolated static func loadActiveSpeakingAudioTakes(
        db: DatabaseManager, sessionId: Int64, observabilityRecorder: ObservabilityRecorder?
    ) -> [SpeakingAudioTakeRecord] {
        do {
            return try db.fetchSpeakingAudioTakes(speakingSessionID: sessionId, activeOnly: true, limit: 200)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.ui.error(
                "Speaking review failed to fetch audio takes (session_id=\(sessionId)): \(detail, privacy: .public)"
            )
            observabilityRecorder?.recordErrorAndRecovery(
                category: .database,
                source: "speaking_review",
                code: "speaking_audio_takes_load_failed",
                message: detail,
                extra: ["speaking_session_id": "\(sessionId)"]
            )
            return []
        }
    }
}
