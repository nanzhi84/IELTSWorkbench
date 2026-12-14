import AppKit
import Combine
import IELTSData
import SwiftUI

@MainActor
private final class ListeningAudioBridge: ObservableObject {
    let controller = ListeningAudioController()
    @Published private(set) var isReady = false
    @Published private(set) var activePart = 1
    private var cancellables: Set<AnyCancellable> = []

    init() {
        isReady = controller.isReady
        activePart = controller.activePart
        controller.$isReady.removeDuplicates().sink { [weak self] in self?.isReady = $0 }.store(in: &cancellables)
        controller.$activePart.removeDuplicates().sink { [weak self] in self?.activePart = $0 }.store(in: &cancellables)
    }
}

@MainActor
private final class ListeningTranscriptPlaybackSync: ObservableObject {
    private var timedEntries: [(surfaceId: String, startSec: Double)] = []
    private var entriesAreSorted = true
    private var lastPlaybackBlockId: String?
    private weak var surfaceController: SourceTextSurfaceController?
    private weak var audioController: ListeningAudioController?

    func configure(
        timedEntries: [(String, Double)], surfaceController: SourceTextSurfaceController, audioController: ListeningAudioController
    ) {
        self.timedEntries = timedEntries
        entriesAreSorted = zip(timedEntries, timedEntries.dropFirst()).allSatisfy { $0.1 <= $1.1 }
        self.surfaceController = surfaceController
        self.audioController = audioController
        handleTimeTick(audioController.currentTime)
    }

    func reset() {
        timedEntries = []
        entriesAreSorted = true
        setPlaybackBlock(nil)
    }

    func handleTimeTick(_ seconds: Double) {
        guard let audioController, audioController.isReady, seconds.isFinite, (audioController.isPlaying || seconds > 0.05) else {
            setPlaybackBlock(nil)
            return
        }
        let threshold = seconds + 0.15
        let matched: String?
        if !entriesAreSorted {
            matched = timedEntries.last { $0.startSec <= threshold }?.surfaceId
        } else {
            let lo = timedEntries.partitionPoint { $0.startSec > threshold }
            matched = lo > 0 ? timedEntries[lo - 1].surfaceId : nil
        }
        setPlaybackBlock(matched)
    }

    private func setPlaybackBlock(_ blockId: String?) {
        guard lastPlaybackBlockId != blockId else { return }
        lastPlaybackBlockId = blockId
        surfaceController?.setPlaybackBlockId(blockId)
    }
}

struct ListeningReviewView: View {
    let log: PracticeLog?
    let databaseManager: DatabaseManager
    @Binding var onlyWrong: Bool
    @Binding var selectedErrorType: String?
    let refreshToken: Int
    var isActive = true
    var partFocusRequest: ReviewPartFocusRequest? = nil
    var observabilityRecorder: ObservabilityRecorder? = nil
    let onDataMutated: () -> Void
    var onClipSaved: (() -> Void)? = nil
    var onClipRemoved: (() -> Void)? = nil
    var onShowNotice: ((String, DSStatusPill.Kind) -> Void)? = nil

    private struct ResolvedTranscriptEntry: Sendable {
        let surfaceId: String
        let part: Int
        let block: ContentBlock
        let surfaceBlock: SourceTextBlock
    }

    private struct TranscriptScope: Sendable {
        var entries: [ResolvedTranscriptEntry] = []
        var surfaceBlocks: [SourceTextBlock] = []
        var surfaceIdByQId: [Int64: String] = [:]
        static let empty = TranscriptScope()
    }

    private struct ListeningAttemptRenderModel: ObjectiveAttemptModel {
        var logId: Int64?
        var questionIndex = ObjectiveReviewQuestionIndex.empty
        var materials: [PracticeMaterial] = []
        var recoveryBundle = RecoveredQuestionGroupBundle()
        var audioPartSegments: [AudioPartSegment] = []
        var hasTranscriptBlocks = false
        var hasLocalAudio = false
        var usesCombinedSingleFile = false
        var scopes: [Int: TranscriptScope] = [:]
        var audioTimestampByQId: [Int64: Double] = [:]
        var audioMarkers: [AudioQuestionMarker] = []
        var groupImagePathsByIndex: [Int: [String]] = [:]
        var initialClippedTexts: [String] = []

        static let empty = ListeningAttemptRenderModel()
    }

    @State private var renderModel = ListeningAttemptRenderModel.empty
    @State private var renderDataEpoch: UInt64 = 0
    @State private var state = ObjectiveReviewCoreState()
    @StateObject private var audio = ListeningAudioBridge()
    @StateObject private var hosts = ObjectiveReviewPaneControllers()
    @StateObject private var playbackSync = ListeningTranscriptPlaybackSync()

    private var audioController: ListeningAudioController { audio.controller }
    private var activeDerivedListState: ObjectiveReviewDerivedListState {
        state.activeDerivedListState(for: renderModel, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
    }
    private var filteredQuestions: [QuestionItem] { activeDerivedListState.filteredQuestions }
    private var hasAnyTranscriptOrLocalAudio: Bool { renderModel.hasTranscriptBlocks || renderModel.hasLocalAudio }
    private var selectedQuestion: QuestionItem? {
        state.selectedQuestionId.flatMap { renderModel.questionsById[$0] } ?? filteredQuestions.first
    }

    private var missingTranscriptPart: Int? {
        guard !renderModel.usesCombinedSingleFile else { return nil }
        let hasPartedMaterials = renderModel.materials.contains { $0.part > 0 }
        if let qPart = selectedQuestion?.part, qPart > 0, hasPartedMaterials {
            if !renderModel.materials.contains(where: { $0.part == qPart && $0.hasContentBlocks }) {
                return qPart
            }
        }
        if renderModel.materials.count > 1, audio.activePart > 0,
           (renderModel.scopes[audio.activePart]?.entries.isEmpty ?? true)
        {
            return audio.activePart
        }
        return nil
    }

    private var activeScope: TranscriptScope {
        if renderModel.usesCombinedSingleFile { return renderModel.scopes[0] ?? .empty }
        let hasPartedMaterials = renderModel.materials.contains { $0.part > 0 }
        if let qPart = selectedQuestion?.part, qPart > 0, hasPartedMaterials,
           !renderModel.materials.contains(where: { $0.part == qPart })
        {
            return .empty
        }
        if renderModel.materials.count <= 1 {
            if let only = renderModel.materials.first, let qPart = selectedQuestion?.part,
               qPart > 0, only.part > 0, only.part != qPart
            {
                return .empty
            }
            return renderModel.scopes[0] ?? .empty
        }
        return renderModel.scopes[audio.activePart] ?? .empty
    }

    private var transcriptOnlyPartBinding: Binding<AudioPartSegment> {
        Binding(
            get: {
                renderModel.audioPartSegments.first { $0.part == audio.activePart }
                    ?? renderModel.audioPartSegments.first ?? AudioPartSegment(part: 1, title: "Part 1")
            },
            set: { audioController.selectPart($0.part, autoPlay: false, trigger: "tab") }
        )
    }

    var body: some View {
        ObjectiveReviewAttemptShell(
            log: log, skill: .listening, databaseManager: databaseManager, hasDualPane: hasAnyTranscriptOrLocalAudio,
            isActive: isActive, model: $renderModel, state: $state,
            activeSelectedQuestionId: selectedQuestion?.id, hasLocalAudio: renderModel.hasLocalAudio,
            activePartForTranscript: renderModel.usesCombinedSingleFile ? 0 : audio.activePart,
            isAudioReady: audio.isReady, dataEpoch: renderDataEpoch, onBumpDataEpoch: { renderDataEpoch &+= 1 },
            onlyWrong: $onlyWrong, selectedErrorType: $selectedErrorType,
            hosts: hosts, refreshToken: refreshToken, partFocusRequest: partFocusRequest,
            observabilityRecorder: observabilityRecorder,
            audioTimestampProvider: { renderModel.audioTimestampByQId[$0.id] },
            onLoad: loadData, onClearEmpty: clearEmptyState,
            onBeforeAppear: { wirePlaybackClockSync() },
            onDeactivate: { audioController.pause() },
            onLogChanged: {
                audioController.cleanup()
                playbackSync.reset()
            },
            onKeyDown: handleKeyDown,
            onApplyCaptureScrollToCards: applyCaptureScrollToCards,
            onPartFocusChanged: { _ = applyPartFocusRequestIfReady($0) },
            onSelectQuestion: { selectQuestion($0, forceScrollTranscript: true, trigger: "card") },
            onSelectQuestionNumber: {
                if let target = question(forQNum: $0) { selectQuestion(target, forceScrollTranscript: true, trigger: "number") }
            },
            onPlayAudio: { playQuestionWithLeadIn($0, trigger: "question_replay") },
            onTapParaphrase: hasAnyTranscriptOrLocalAudio ? { focusParaphrase($1, for: $0) } : nil,
            paraphraseContextCandidatesProvider: paraphraseContextCandidates,
            onDataMutated: onDataMutated, onClipSaved: onClipSaved, onClipRemoved: onClipRemoved, onShowNotice: onShowNotice,
            leftPane: audioAndTranscriptPane
        )
        .obsScreen("review.listening")
        .obsEntityContext(log.map { ["log_id": "\($0.id)", "skill": "listening"] } ?? ["skill": "listening"])
        .onDisappear {
            hosts.loadGate.cancel()
            audioController.onCurrentTimeChanged = nil
            playbackSync.reset()
            audioController.cleanup()
            audioController.onAudioPlaySpanCompleted = nil
            audioController.onPartSwitched = nil
            audioController.onAudioError = nil
            audioController.onAudioLoaded = nil
            audioController.onAudioRetry = nil
            state.resetForDisappear(hosts: hosts)
            renderModel = .empty
        }
        .onChange(of: audio.activePart) { _, _ in refreshPlaybackSyncEntries() }
        .onChange(of: audio.isReady) { _, _ in playbackSync.handleTimeTick(audioController.currentTime) }
    }

    private func question(forQNum qNum: Int) -> QuestionItem? {
        filteredQuestions.first(where: { $0.qNum == qNum }) ?? renderModel.questionsByQNum[qNum]
    }

    private func selectAndScrollToQuestion(_ item: QuestionItem, trigger: String) {
        selectQuestion(item, forceScrollTranscript: true, trigger: trigger)
        state.scrollToQuestionToken = UUID()
    }

    @discardableResult
    private func applyPartFocusRequestIfReady(_ request: ReviewPartFocusRequest?, scrollImmediately: Bool = true) -> Bool {
        guard let matched = state.consumePartFocusMatch(request, model: renderModel, filteredQuestions: filteredQuestions) else {
            return false
        }
        if scrollImmediately { selectAndScrollToQuestion(matched, trigger: "deep_link") }
        else { state.selectedQuestionId = matched.id }
        return true
    }

    private func wirePlaybackClockSync(logId explicitLogId: Int64? = nil) {
        audioController.onCurrentTimeChanged = { [weak playbackSync] in playbackSync?.handleTimeTick($0) }
        let recorder = observabilityRecorder
        let resolvedLogId = explicitLogId ?? log?.id
        audioController.onAudioPlaySpanCompleted = { recorder?.recordAudioSpan($0) }
        audioController.onPartSwitched = { fromPart, toPart, trigger in
            guard let logId = resolvedLogId, fromPart != toPart else { return }
            recorder?.recordUIEvent(
                type: .partSwitch, entityType: "part", entityId: "listening:\(logId):p\(toPart)",
                meta: ObjectiveReviewNavigation.partSwitchMeta(
                    skill: .listening, logId: logId, fromPart: fromPart, toPart: toPart, trigger: trigger
                )
            )
        }
        audioController.onAudioError = { code, message in
            let sanitized = ObsSanitizer.sanitizeText(message, maxLength: 256)
            recorder?.recordUIEvent(
                type: .uiError, entityType: "listening_audio", entityId: code,
                meta: [
                    "source_module": "listening_audio", "source": "listening_audio",
                    "code": code, "log_id": "\(resolvedLogId ?? 0)", "message": sanitized,
                ]
            )
            recorder?.recordEdgeState(
                kind: .mediaMissing, screen: "review.listening", detail: code,
                extra: ["log_id": "\(resolvedLogId ?? 0)"]
            )
        }
        audioController.onAudioRetry = { prevMessage in
            recorder?.recordErrorAndRecovery(
                category: .audio, source: "listening_audio", code: "audio_retry",
                message: prevMessage, recovery: .retry,
                extra: ["skill": "listening", "log_id": "\(resolvedLogId ?? 0)"]
            )
        }
        audioController.onAudioLoaded = { loadMs, url in
            guard loadMs > 50.0 else { return }
            recorder?.recordPerfSample(
                kind: .fluidity, metricName: ObsPerfMetricName.audioLoadMs,
                value: (loadMs * 1000.0).rounded() / 1000.0, unit: "ms",
                meta: ["skill": "listening", "log_id": "\(resolvedLogId ?? 0)", "file": url.lastPathComponent]
            )
        }
    }

    private func refreshPlaybackSyncEntries() {
        let timed = activeScope.entries.compactMap { e -> (String, Double)? in
            e.block.startSec.flatMap { $0.isFinite ? (e.surfaceId, $0) : nil }
        }
        playbackSync.configure(timedEntries: timed, surfaceController: hosts.surfaceController, audioController: audioController)
    }

    private func audioAndTranscriptPane(for log: PracticeLog, clipSave: ReviewClipSaveContext) -> some View {
        let scope = activeScope
        let entries = scope.entries
        let highlightState = selectedQuestion.map {
            ObjectiveReviewNavigation.buildSourceHighlightState(
                activeBlockId: scope.surfaceIdByQId[$0.id], anchor: renderModel.anchorsByQId[$0.id],
                focusedQuoteOverride: state.focusedQuoteOverride, clippedTexts: state.clips.texts
            )
        } ?? SourceTextHighlightState(clippedTexts: state.clips.texts)

        return VStack(spacing: 0) {
            if renderModel.hasLocalAudio {
                ListeningAudioPlayerView(
                    controller: audioController, parts: renderModel.audioPartSegments,
                    markers: renderModel.audioMarkers,
                    onSelectPart: { _ in hosts.surfaceController.resumePlaybackAutoScroll() },
                    onSelectMarker: {
                        if let matched = question(forQNum: $0.qNum) { selectAndScrollToQuestion(matched, trigger: "marker") }
                    }
                )
            } else if renderModel.hasTranscriptBlocks {
                AudioPlayerStatusRow(icon: .volumeSlash, message: "本地听力录音暂不可用") {
                    if renderModel.audioPartSegments.count > 1 {
                        FlatTabs(items: renderModel.audioPartSegments, selection: transcriptOnlyPartBinding, title: { "P\($0.part)" })
                            .obsControlId("listening_part_tabs")
                    }
                }
                .padding(.top, DS.Space.splitInset).padding(.horizontal, DS.Space.splitInset)
                .padding(.bottom, DS.Space.s4).background(DS.Color.canvas)
            }

            if entries.isEmpty {
                let missingPart = missingTranscriptPart
                DSEmptyState(
                    missingPart.map { "Part \($0) 暂缺原文脚本" } ?? "暂无原文",
                    detail: missingPart != nil ? "本次记录未包含该部分的听力脚本，可重新抓取结果页补全素材。" : nil,
                    icon: .infoCircle3,
                    layout: .compact
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Color.canvas)
            } else {
                let recordClick: (String, Int, String, [String: String]) -> Void = { entityId, part, action, extra in
                    var meta = ["skill": "listening", "log_id": "\(log.id)", "part": "\(part)", "action": action]
                    extra.forEach { meta[$0.key] = $0.value }
                    observabilityRecorder?.recordUIEvent(
                        type: .transcriptBlockClick, entityType: "transcript_block", entityId: entityId, meta: meta
                    )
                }
                ObjectiveReviewSourceClipHost(
                    skill: .listening, log: log, title: nil, topContentInset: DS.Space.s2,
                    blocks: scope.surfaceBlocks,
                    highlightState: highlightState, scrollRequest: state.scrollRequest, hosts: hosts, clipSave: clipSave,
                    onTapTimestamp: { seconds in
                        let part = audioController.activePart
                        recordClick("listening:\(log.id):p\(part)", part, "timestamp", ["sec": String(format: "%.2f", seconds)])
                        if audioController.isReady { audioController.seek(to: seconds, autoPlay: true, trigger: "transcript_timestamp") }
                    },
                    onTapBlock: { tappedSurfaceId in
                        let part = entries.first { $0.surfaceId == tappedSurfaceId }?.part ?? audioController.activePart
                        recordClick(tappedSurfaceId, part, "block", ["block_id": tappedSurfaceId])
                        state.handleTapBlock(
                            matchingQuestion: filteredQuestions.first { scope.surfaceIdByQId[$0.id] == tappedSurfaceId },
                            hosts: hosts
                        )
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(DS.Color.canvas)
    }

    private nonisolated static func matchByTextOrId<E>(
        for item: QuestionItem, anchor: EvidenceAnchor?, in pool: [E],
        idMatch: (E, String) -> Bool, textOf: (E) -> String, filter: (E) -> Bool = { _ in true }
    ) -> E? {
        if let anchor {
            if let blockId = anchor.blockId.dsNonEmpty,
               let hit = pool.first(where: { filter($0) && idMatch($0, blockId) }) { return hit }
            let quote = anchor.evidenceQuote.dsTrimmed
            if quote.count >= 6, let hit = pool.first(where: { filter($0) && textOf($0).localizedCaseInsensitiveContains(quote) }) {
                return hit
            }
        }
        let excerpt = item.effectiveOfficialExplanation
        if excerpt.count >= 12, !["定位词", "解题思路", "文中对应点"].contains(where: excerpt.hasPrefix) {
            return pool.first(where: { filter($0) && textOf($0).localizedCaseInsensitiveContains(excerpt) })
        }
        return nil
    }

    private nonisolated static func resolveTranscriptEntry(
        for item: QuestionItem, anchor: EvidenceAnchor?, in entries: [ResolvedTranscriptEntry]
    ) -> ResolvedTranscriptEntry? {
        guard !entries.isEmpty else { return nil }
        let partEntries = entries.filter { $0.part == item.part }
        let hasPartedEntries = entries.contains { $0.part > 0 }
        let pool: [ResolvedTranscriptEntry]
        if !partEntries.isEmpty {
            pool = partEntries
        } else if item.part > 0 && hasPartedEntries {
            return nil
        } else {
            pool = entries
        }
        if let hit = matchByTextOrId(
            for: item, anchor: anchor, in: pool,
            idMatch: { $0.block.id.caseInsensitiveCompare($1) == .orderedSame || $0.surfaceId.caseInsensitiveCompare($1) == .orderedSame },
            textOf: \.block.text
        ) { return hit }
        if let ts = anchor?.audioStartSec, ts.isFinite {
            let timed = pool.filter { $0.block.startSec?.isFinite ?? false }
            return timed.last { ($0.block.startSec ?? .infinity) <= ts + 0.25 }
                ?? timed.min { abs(($0.block.startSec ?? 0) - ts) < abs(($1.block.startSec ?? 0) - ts) }
        }
        return nil
    }

    private nonisolated static func computeAudioTimestamp(
        for item: QuestionItem, anchor: EvidenceAnchor?, materials: [PracticeMaterial]
    ) -> Double? {
        if let explicit = anchor?.audioStartSec, explicit.isFinite, explicit >= 0 { return explicit }
        let matchedMaterial = materials.first { $0.part == item.part } ?? (item.part <= 0 ? materials.first : nil)
        guard let blocks = matchedMaterial?.contentBlocks, !blocks.isEmpty else { return nil }
        return matchByTextOrId(
            for: item, anchor: anchor, in: blocks,
            idMatch: { $0.id.caseInsensitiveCompare($1) == .orderedSame }, textOf: \.text,
            filter: { ($0.startSec.map { $0.isFinite && $0 >= 0 }) ?? false }
        )?.startSec
    }

    private func recordQuestionClick(_ item: QuestionItem, trigger: String, extraMeta: [String: String]? = nil) {
        var meta = ObjectiveReviewNavigation.questionClickMeta(skill: .listening, item: item, trigger: trigger)
        if let extraMeta {
            for (k, v) in extraMeta { meta[k] = v }
        }
        observabilityRecorder?.recordUIEvent(
            type: .questionClick, entityType: "question", entityId: "\(item.id)",
            meta: meta, surface: "review.listening", controlId: "question_click"
        )
    }

    private func syncPartIfSeparateFile(for part: Int, trigger: String) {
        if !renderModel.usesCombinedSingleFile,
           renderModel.audioPartSegments.contains(where: { $0.part == part }), audioController.activePart != part {
            audioController.selectPart(part, autoPlay: false, trigger: trigger)
        }
    }

    private func selectQuestion(_ item: QuestionItem, forceScrollTranscript: Bool, trigger: String?) {
        state.selectBase(item, hosts: hosts, dismissSourceOnlyIfDraftActive: !forceScrollTranscript)
        if let trigger { recordQuestionClick(item, trigger: trigger) }
        syncPartIfSeparateFile(for: item.part, trigger: trigger == "deep_link" ? "deep_link" : "question")
        guard forceScrollTranscript, let surfaceId = activeScope.surfaceIdByQId[item.id] else { return }
        let quote = renderModel.anchorsByQId[item.id]?.evidenceQuote.dsNonEmpty
        state.scrollRequest = SourceTextScrollRequest(blockId: surfaceId, quote: quote)
    }

    private func playQuestionWithLeadIn(_ item: QuestionItem, trigger: String = "question_replay") {
        selectQuestion(item, forceScrollTranscript: true, trigger: trigger)
        guard (audioController.isReady || audioController.isLoading), let seconds = renderModel.audioTimestampByQId[item.id] else { return }
        audioController.playFrom(part: item.part, seconds: seconds, leadIn: 3.0, trigger: "question_replay")
    }

    private func focusParaphrase(_ sourcePhrase: String, for item: QuestionItem) {
        let trimmed = sourcePhrase.dsNonEmpty
        state.selectBase(item, hosts: hosts, dismissSourceOnlyIfDraftActive: false, quoteOverride: trimmed)
        recordQuestionClick(
            item, trigger: "paraphrase",
            extraMeta: ["phrase": trimmed ?? sourcePhrase]
        )
        syncPartIfSeparateFile(for: item.part, trigger: "question")
        let entries = activeScope.entries
        let target = trimmed.flatMap { q in entries.first { $0.block.text.localizedCaseInsensitiveContains(q) } }
            ?? Self.resolveTranscriptEntry(for: item, anchor: renderModel.anchorsByQId[item.id], in: entries)
        if let target { state.scrollRequest = SourceTextScrollRequest(blockId: target.surfaceId, quote: trimmed) }
    }

    private func paraphraseContextCandidates(for item: QuestionItem) -> [String] {
        let resolved = Self.resolveTranscriptEntry(
            for: item, anchor: renderModel.anchorsByQId[item.id], in: activeScope.entries
        ).map { [$0.block.text] } ?? []
        return ObjectiveReviewNavigation.collectUniqueTexts([
            resolved,
            renderModel.materials.first { $0.part == item.part }?.contentBlocks.map(\.text) ?? [],
            renderModel.materials.flatMap { $0.contentBlocks.map(\.text) },
        ])
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard !hosts.hasActiveBlockingInput else { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let logIdMeta = log.map { ["log_id": "\($0.id)"] } ?? [:]
        if prefs.matches(.audioSkipBackward, event: event) {
            guard audioController.isReady else { return false }
            var meta = logIdMeta
            meta["delta_sec"] = "-5"
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "audio_skip_backward", surface: "review.listening", event: event, meta: meta
            )
            audioController.skip(by: -5, trigger: "hotkey")
            return true
        }
        if prefs.matches(.audioSkipForward, event: event) {
            guard audioController.isReady else { return false }
            var meta = logIdMeta
            meta["delta_sec"] = "5"
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "audio_skip_forward", surface: "review.listening", event: event, meta: meta
            )
            audioController.skip(by: 5, trigger: "hotkey")
            return true
        }
        if prefs.matches(.toggleAudioPlayPause, event: event) {
            guard audioController.isReady else { return false }
            var meta = logIdMeta
            meta["was_playing"] = audioController.isPlaying ? "1" : "0"
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "toggle_audio_play_pause", surface: "review.listening", event: event, meta: meta
            )
            audioController.togglePlayPause(trigger: "hotkey")
            return true
        }
        if prefs.matchesReplayAudio(event, isTextInputFocused: false) {
            guard let item = selectedQuestion else { return false }
            var meta = logIdMeta
            meta["q_num"] = "\(item.qNum)"
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "replay_question_audio", surface: "review.listening", event: event, meta: meta
            )
            playQuestionWithLeadIn(item, trigger: "keyboard_r")
            return true
        }
        if let next = ObjectiveReviewNavigation.nextQuestionForKeyEvent(
            event, in: filteredQuestions, selectedId: state.selectedQuestionId
        ) {
            var meta = logIdMeta
            meta["q_num"] = "\(next.qNum)"
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "review_question_nav", surface: "review.listening", event: event, meta: meta
            )
            selectAndScrollToQuestion(next, trigger: "keyboard")
            return true
        }
        return false
    }

    private func clearEmptyState() {
        renderModel = .empty
        state.clearEmpty()
        playbackSync.reset()
        audioController.cleanup()
    }

    private func loadData(resetSelection: Bool, reconfigureAudio: Bool) {
        guard let log else {
            hosts.loadGate.cancel()
            clearEmptyState()
            return
        }
        let db = databaseManager
        let targetLog = log
        let recorder = observabilityRecorder

        hosts.loadGate.run(work: {
            let (bundle, clips) = try ObjectiveReviewNavigation.fetchBundleAndClips(db: db, log: targetLog, skill: .listening)
            let materials = bundle.materials.sortedByKeyIfNeeded(\.part)
            let wasAlreadySorted = materials == bundle.materials
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let built = Self.buildRenderModel(
                logId: targetLog.id, questions: bundle.items, materials: materials,
                preRecoveredBundle: wasAlreadySorted ? bundle.recoveredGroups : nil,
                clippedTexts: clips, attachmentStore: db.attachmentStore
            )
            ReviewPerfLog.recordRenderIfSlow(
                recorder: recorder, component: "listening_build_render_model", startNs: t0,
                meta: ["log_id": "\(targetLog.id)", "questions": "\(bundle.items.count)"]
            )
            return built
        }) { result in
            guard self.log?.id == targetLog.id else { return }
            let prevSegments = renderModel.audioPartSegments
            state.handleLoadResult(
                result, targetLogId: targetLog.id, isActive: isActive, resetSelection: resetSelection,
                extraFlag: reconfigureAudio, model: &renderModel, onlyWrong: onlyWrong,
                selectedErrorType: selectedErrorType, epoch: &renderDataEpoch, errorPrefix: "加载听力复盘失败",
                onShowNotice: onShowNotice, ensureValid: ensureValidSelection,
                onCommitted: { built in
                    let focusedViaPart = applyPartFocusRequestIfReady(partFocusRequest, scrollImmediately: false)
                    wirePlaybackClockSync(logId: built.logId)
                    let shouldConfigureAudio = reconfigureAudio || built.audioPartSegments != prevSegments
                        || audioController.configuredParts != built.audioPartSegments
                        || (!audioController.isReady && !audioController.isLoading && built.hasLocalAudio)
                    if shouldConfigureAudio {
                        let initialPart: Int? = (reconfigureAudio || audioController.loadedURL == nil)
                            ? (selectedQuestion?.part ?? built.materials.first?.part) : nil
                        audioController.configure(parts: built.audioPartSegments, initialPart: initialPart, logId: built.logId)
                    }
                    if focusedViaPart, let focusedQuestion = selectedQuestion {
                        selectAndScrollToQuestion(focusedQuestion, trigger: "deep_link")
                    }
                    if !built.hasLocalAudio && built.hasTranscriptBlocks {
                        observabilityRecorder?.recordEdgeState(
                            kind: .mediaMissing, screen: "review.listening", detail: "listening_local_audio_missing",
                            extra: ["log_id": "\(built.logId ?? 0)"]
                        )
                    }
                    refreshPlaybackSyncEntries()
                },
                applyCaptureScroll: applyCaptureScrollToCards
            )
        }
    }

    private nonisolated static func buildRenderModel(
        logId: Int64, questions: [QuestionItem], materials: [PracticeMaterial],
        preRecoveredBundle: RecoveredQuestionGroupBundle? = nil, clippedTexts: [String], attachmentStore: AttachmentStore
    ) -> ListeningAttemptRenderModel {
        let recoveryBundle = preRecoveredBundle ?? ObjectiveMaterialNormalizer.recoverGroups(for: questions, existingMaterials: materials)
        let questionIndex = ObjectiveReviewQuestionIndex(questions: questions, recoveryBundle: recoveryBundle)
        let anchorsByQId = questionIndex.anchorsByQId
        let audioSegments = materials.map { m in
            AudioPartSegment(
                part: m.part, title: m.title.dsNonEmpty ?? "Part \(m.part)",
                startSec: m.contentBlocks.compactMap(\.startSec).filter(\.isFinite).min(),
                localAudioURL: attachmentStore.existingFileURL(forRelativePath: m.audioLocalPath)
            )
        }
        let usesCombinedSingleFile = audioSegments.count > 1 && Set(audioSegments.compactMap(\.localAudioURL)).count == 1
        let isSeparateParts = !usesCombinedSingleFile && materials.count > 1
        func makeScope(_ entries: [ResolvedTranscriptEntry]) -> TranscriptScope {
            var idMap: [Int64: String] = Dictionary(minimumCapacity: questions.count)
            for item in questions {
                if let e = resolveTranscriptEntry(for: item, anchor: anchorsByQId[item.id], in: entries) { idMap[item.id] = e.surfaceId }
            }
            return TranscriptScope(entries: entries, surfaceBlocks: entries.map(\.surfaceBlock), surfaceIdByQId: idMap)
        }

        var scopes: [Int: TranscriptScope] = [:]
        var allEntries: [ResolvedTranscriptEntry] = []
        for material in materials {
            let partEntries: [ResolvedTranscriptEntry] = material.contentBlocks.enumerated().map { index, block in
                let baseId = block.id.dsNonEmpty ?? "s\(index + 1)"
                let surfaceId = isSeparateParts ? baseId : (materials.count > 1 ? "p\(material.part)-\(baseId)" : baseId)
                let surface = SourceTextBlock(
                    id: surfaceId, label: formatTranscriptGutterLabel(for: block),
                    speaker: formatTranscriptSpeaker(for: block), text: block.text, timestampSec: block.startSec
                )
                return ResolvedTranscriptEntry(surfaceId: surfaceId, part: material.part, block: block, surfaceBlock: surface)
            }
            if isSeparateParts { scopes[material.part] = makeScope(partEntries) } else { allEntries.append(contentsOf: partEntries) }
        }
        if !isSeparateParts && !allEntries.isEmpty { scopes[0] = makeScope(allEntries) }

        var timestampByQId: [Int64: Double] = [:]
        var markers: [AudioQuestionMarker] = []
        for item in questions {
            if let ts = computeAudioTimestamp(for: item, anchor: anchorsByQId[item.id], materials: materials) {
                timestampByQId[item.id] = ts
                if !item.isCorrect { markers.append(.init(qNum: item.qNum, part: item.part, startSec: ts)) }
            }
        }

        return ListeningAttemptRenderModel(
            logId: logId, questionIndex: questionIndex, materials: materials, recoveryBundle: recoveryBundle,
            audioPartSegments: audioSegments, hasTranscriptBlocks: materials.contains(where: \.hasContentBlocks),
            hasLocalAudio: audioSegments.contains { $0.localAudioURL != nil }, usesCombinedSingleFile: usesCombinedSingleFile,
            scopes: scopes, audioTimestampByQId: timestampByQId, audioMarkers: markers,
            groupImagePathsByIndex: ReviewQuestionMutationHelper.resolveGroupImagePaths(
                for: recoveryBundle.groups, attachmentStore: attachmentStore
            ),
            initialClippedTexts: clippedTexts
        )
    }

    private func applyCaptureScrollToCards() {
        guard let target = ObjectiveReviewNavigation.captureTargetQuestion(in: filteredQuestions) else { return }
        selectQuestion(target, forceScrollTranscript: true, trigger: nil)
        state.focusCaptureCard(target, hosts: hosts)
    }

    private func ensureValidSelection() { state.ensureValidSelection(in: filteredQuestions) }

    private nonisolated static func formatTranscriptGutterLabel(for block: ContentBlock) -> String? {
        if let ts = block.startSec, ts.isFinite { return AudioPlayerFormatting.formatTime(ts) }
        return block.label.dsNonEmpty.flatMap { $0.count <= 6 ? $0 : nil }
    }

    private nonisolated static func formatTranscriptSpeaker(for block: ContentBlock) -> String? {
        if let speaker = block.speaker?.dsNonEmpty { return speaker }
        guard let raw = block.label.dsNonEmpty else { return nil }
        if block.startSec != nil, !raw.contains("["), !raw.contains(":") { return raw }
        return (block.startSec == nil && raw.count > 6) ? raw : nil
    }
}
