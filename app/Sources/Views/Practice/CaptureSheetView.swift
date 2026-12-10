import AppKit
import Foundation
import IELTSData
import IELTSWeb
import ImageIO
import OSLog
import SwiftUI

// MARK: - Domain-Scoped Practice Draft & Observability Helpers (Zero Extensions on IELTSData)

enum PracticeDraftHelpers {
    nonisolated static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    nonisolated static func nonEmpty(_ text: String?) -> String? { text.map(trimmed).flatMap { $0.isEmpty ? nil : $0 } }

    nonisolated static func draftMetadata(of draft: CaptureDraft) -> (fp: String, url: String, title: String, skill: Skill) {
        switch draft {
        case .objectiveTest(let o): (trimmed(o.captureFingerprint), trimmed(o.sourceUrl), o.testName, o.skill)
        case .writing(let w): (trimmed(w.captureFingerprint), trimmed(w.sourceUrl), w.testName, .writing)
        case .speaking(let s): (trimmed(s.captureFingerprint), trimmed(s.sourceUrl), s.topicTitle, .speaking)
        case .snapshot(let s): ("", trimmed(s.sourceUrl), s.pageTitle, Skill(rawValue: trimmed(s.skillHint).lowercased()) ?? .reading)
        }
    }

    nonisolated static func isTerminalParseFailure(_ ctx: CaptureRunContext?) -> Bool {
        ctx?.parseErrorCode == "invalid_json" || ctx?.parseErrorCode == "invalid_json_root"
    }

    nonisolated static func hasDifferentWritingEssay(_ draft: CaptureDraft, than otherEssayText: String) -> Bool {
        guard case .writing(let w) = draft else { return false }
        let incoming = DatabaseManager.canonicalWritingComparisonText(w.essayText)
        return !incoming.isEmpty && incoming != DatabaseManager.canonicalWritingComparisonText(otherEssayText)
    }

    nonisolated static func withSanitizedTitle(_ draft: CaptureDraft) -> CaptureDraft {
        switch draft {
        case .objectiveTest(var o):
            o.testName = nonEmpty(o.testName) ?? (o.skill == .listening ? "IELTS Listening" : "IELTS Reading")
            return .objectiveTest(o)
        case .writing(var w):
            w.testName = nonEmpty(w.testName) ?? "IELTS Writing"
            return .writing(w)
        case .speaking(var s):
            s.topicTitle = nonEmpty(s.topicTitle) ?? "IELTS Speaking"
            return .speaking(s)
        case .snapshot:
            return draft
        }
    }

    nonisolated static func makeCaptureRunDraft(
        draft: CaptureDraft? = nil, fingerprint: String, runContext: CaptureRunContext?, outcome: ObsCaptureOutcome,
        sourceUrlOverride: String? = nil, pageKindOverride: String? = nil, mediaMs: Double = 0, dbMs: Double = 0,
        errorCode: String? = nil, errorDetail: String? = nil, rawCaptureId: Int64? = nil,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaExtra: [String: String]? = nil
    ) -> ObsCaptureRunDraft {
        let sourceUrl = sourceUrlOverride ?? draft.flatMap { nonEmpty(draftMetadata(of: $0).url) } ?? (runContext?.sourceUrl ?? "")
        let pageKind = pageKindOverride ?? draft.map {
            KoolearnCaptureParser.canonicalPageKind(for: $0, fallback: runContext?.pageKind ?? "unknown")
        } ?? (runContext?.pageKind ?? "unknown")
        let metaJSON = metaExtra.map {
            runContext?.makeMetaJSON(extra: $0) ?? ObsCompactJSON.encodeDictionary($0)
        } ?? runContext?.makeMetaJSON()
        return ObsCaptureRunDraft(
            runId: runContext?.runId ?? UUID().uuidString.lowercased(),
            sourceUrl: sourceUrl, pageKind: pageKind, captureFingerprint: fingerprint.isEmpty ? nil : fingerprint,
            outcome: outcome, jsRetries: runContext?.jsRetries ?? 0, parseMs: runContext?.parseMs ?? 0,
            mediaMs: mediaMs, dbMs: dbMs, payloadBytes: runContext?.payloadBytes ?? 0,
            errorCode: errorCode, errorDetail: errorDetail, rawCaptureId: rawCaptureId,
            qualityJSON: qualityJSON, anomaliesJSON: anomaliesJSON,
            richnessBefore: richnessBefore, richnessAfter: richnessAfter, metaJSON: metaJSON
        )
    }
}

/// Capture Confirmation Modal Sheet (`捕获确认`, §4.3).
public struct CaptureSheetView: View {
    nonisolated private static let logger = Logger(subsystem: "com.ielts.workbench", category: "CaptureSheetView")
    private static let sheetWidth: CGFloat = 680
    private static var sheetContentWidth: CGFloat { sheetWidth - DS.Space.s9 * 2 }

    private enum MediaRefKind: Hashable { case chart, audio, image }
    private typealias MediaRef = (kind: MediaRefKind, localPath: String, remoteURL: String)
    private struct DecodedPreviewBitmap: @unchecked Sendable {
        let cgImage: CGImage
        let logicalSize: CGSize
    }

    private let databaseManager: DatabaseManager
    private let observabilityRecorder: ObservabilityRecorder?
    private let runContext: CaptureRunContext?
    private let prepareMediaOutcome: (@Sendable (CaptureDraft) async -> KoolearnMediaDownloader.MediaCacheOutcome)?
    private let onMediaWarning: ((String) -> Void)?
    private let onSaveFailed: (() -> Void)?
    private let onSaved: () -> Void
    private let onCancel: () -> Void

    @State private var draft: CaptureDraft
    @State private var isUpdatingExisting = false
    @State private var isHydratingInitialState: Bool
    @State private var hasHydratedInitialState: Bool
    @State private var manuallyToggledGuessedQNums: Set<Int> = []
    @State private var manuallySelectedErrorTypesByQNum: [Int: String] = [:]
    @State private var isSaving = false
    @State private var isCommittingToDatabase = false
    @State private var savingStatusLabel = ""
    @State private var saveTask: Task<Void, Never>?
    @State private var saveErrorMessage: String?
    @State private var isEditingTitle = false
    @State private var loadedWritingImages: [NSImage] = []
    @State private var isLoadingWritingImages = false
    @State private var speakingLocalUserAudioKeys: Set<String> = []
    @State private var speakingLocalQuestionAudioKeys: Set<String> = []
    @FocusState private var isTitleFocused: Bool

    public init(
        draft: CaptureDraft, databaseManager: DatabaseManager,
        observabilityRecorder: ObservabilityRecorder? = nil, runContext: CaptureRunContext? = nil,
        prepareDraftForSaveWithOutcome: (@Sendable (CaptureDraft) async -> KoolearnMediaDownloader.MediaCacheOutcome)? = nil,
        onMediaWarning: ((String) -> Void)? = nil, onSaveFailed: (() -> Void)? = nil,
        onSaved: @escaping () -> Void, onCancel: @escaping () -> Void
    ) {
        self._draft = State(initialValue: draft)
        let needsHydration: Bool = {
            if case .objectiveTest = draft { return !PracticeDraftHelpers.draftMetadata(of: draft).fp.isEmpty }
            return false
        }()
        self._isHydratingInitialState = State(initialValue: needsHydration)
        self._hasHydratedInitialState = State(initialValue: !needsHydration)
        self.databaseManager = databaseManager
        self.observabilityRecorder = observabilityRecorder
        self.runContext = runContext
        self.prepareMediaOutcome = prepareDraftForSaveWithOutcome
        self.onMediaWarning = onMediaWarning
        self.onSaveFailed = onSaveFailed
        self.onSaved = onSaved
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s9) {
            Group {
                switch draft {
                case .objectiveTest(let objective): objectiveContent(objective)
                case .writing(let writing): writingContent(writing)
                case .speaking(let speaking): speakingContent(speaking)
                case .snapshot(let snapshot): snapshotContent(snapshot)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footerBar
        }
        .padding(DS.Space.s9)
        .frame(width: Self.sheetWidth)
        .frame(minHeight: 480, idealHeight: 580, maxHeight: 720)
        .background(DS.Color.canvas)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous))
        .presentationCornerRadius(DS.Radius.r24)
        .task { await prepareInitialSheetData() }
        .interactiveDismissDisabled(isCommittingToDatabase)
        .onDisappear {
            if !isCommittingToDatabase {
                saveTask?.cancel()
                saveTask = nil
            }
        }
    }

    // MARK: - Off-MainActor Initial Preparation

    nonisolated private static func checkFingerprintExists(_ fp: String, db: DatabaseManager, kind: String) -> Bool {
        guard !fp.isEmpty else { return false }
        do { return try db.captureFingerprintExists(fp) }
        catch {
            logger.notice("\(kind, privacy: .public) fingerprint lookup failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @MainActor
    private func prepareInitialSheetData() async {
        let initialDraft = draft
        let db = databaseManager
        let store = db.attachmentStore
        let fp = PracticeDraftHelpers.draftMetadata(of: initialDraft).fp

        switch initialDraft {
        case .objectiveTest:
            guard !fp.isEmpty else {
                isHydratingInitialState = false
                hasHydratedInitialState = true
                return
            }
            let lookup = await Task.detached(priority: .userInitiated) {
                Result { try db.fetchExistingGuessedMap(forFingerprint: fp) }
            }.value
            guard !Task.isCancelled else { return }
            if case .success(let existingGuessed) = lookup {
                if let existingGuessed {
                    isUpdatingExisting = true
                    applyHydratedGuessedMap(existingGuessed)
                }
                hasHydratedInitialState = true
            } else {
                hasHydratedInitialState = false
            }
            isHydratingInitialState = false

        case .writing(let writing):
            isLoadingWritingImages = !Self.writingImageRefs(for: writing).isEmpty
            let prepared = await Task.detached(priority: .userInitiated) {
                (
                    Self.checkFingerprintExists(fp, db: db, kind: "Writing"),
                    Self.loadWritingChartBitmaps(for: writing, attachmentStore: store)
                )
            }.value
            guard !Task.isCancelled else { return }
            isUpdatingExisting = prepared.0
            loadedWritingImages = prepared.1.map { NSImage(cgImage: $0.cgImage, size: $0.logicalSize) }
            isLoadingWritingImages = false

        case .speaking(let speaking):
            let prepared = await Task.detached(priority: .userInitiated) {
                func cachedKeys(_ extract: (CapturedSpeakingQuestionDraft) -> (local: String, remote: String)) -> Set<String> {
                    Set(speaking.questions.compactMap { q in
                        let pair = extract(q)
                        return Self.resolvedCachedMediaURL(
                            localPath: pair.local, remoteURL: pair.remote, sourceUrl: speaking.sourceUrl, attachmentStore: store
                        ) != nil ? q.normalizedMergeKey : nil
                    })
                }
                return (
                    Self.checkFingerprintExists(fp, db: db, kind: "Speaking"),
                    cachedKeys { ($0.userAudioLocalPath, $0.userAudioUrl) },
                    cachedKeys { ($0.questionAudioLocalPath, $0.questionAudioUrl) }
                )
            }.value
            guard !Task.isCancelled else { return }
            isUpdatingExisting = prepared.0
            speakingLocalUserAudioKeys = prepared.1
            speakingLocalQuestionAudioKeys = prepared.2

        case .snapshot:
            break
        }
    }

    private func applyHydratedGuessedMap(_ existingGuessed: [Int: Bool]) {
        guard case .objectiveTest(var current) = draft else { return }
        let guessedCode = current.skill == .listening ? ListeningErrorType.guessedLucky.rawValue : ReadingErrorType.guessedLucky.rawValue
        for idx in current.items.indices where current.items[idx].isCorrect {
            let qNum = current.items[idx].qNum
            guard !manuallyToggledGuessedQNums.contains(qNum), let wasGuessed = existingGuessed[qNum] else { continue }
            current.items[idx].isGuessed = wasGuessed
            current.items[idx].autoErrorType = wasGuessed ? guessedCode : ""
        }
        draft = .objectiveTest(current)
    }

    // MARK: - Shared Sheet Layout Primitives & Mode Views

    private func draftTitleBinding(fallback: String) -> Binding<String> {
        Binding(
            get: { PracticeDraftHelpers.nonEmpty(PracticeDraftHelpers.draftMetadata(of: draft).title) ?? fallback },
            set: { newValue in
                switch draft {
                case .objectiveTest(var o):
                    o.testName = newValue
                    draft = .objectiveTest(o)
                case .writing(var w):
                    w.testName = newValue
                    draft = .writing(w)
                case .speaking(var s):
                    s.topicTitle = newValue
                    draft = .speaking(s)
                case .snapshot: break
                }
            }
        )
    }

    private func sheetHeader(
        title: String, placeholder: String, focalMetric: String,
        secondaryMetric: String? = nil, secondaryFont: Font = DS.Font.bodyTabular
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
            CaptureInlineEditableTitle(
                text: draftTitleBinding(fallback: title), placeholder: placeholder,
                isEditing: $isEditingTitle, isFocused: $isTitleFocused
            )
            .layoutPriority(1)
            Spacer(minLength: DS.Space.s4)
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                Text(focalMetric).font(DS.Font.focalTabular).foregroundStyle(DS.Color.accent)
                if let secondaryMetric, !secondaryMetric.isEmpty {
                    Text(secondaryMetric).font(secondaryFont).foregroundStyle(DS.Color.inkSecondary)
                }
            }
            .fixedSize()
        }
    }

    private func sheetScrollRail<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.vertical) {
            content()
                .frame(width: Self.sheetContentWidth, alignment: .leading)
                .padding(.leading, DS.Space.s3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, -DS.Space.s3)
        .padding(.trailing, -DS.Space.s6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func readingText(_ text: String, font: Font = DS.Font.reading) -> some View {
        Text(text).font(font).foregroundStyle(DS.Color.ink).lineSpacing(DS.Font.lineSpacingReading)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func objectiveContent(_ objective: CapturedObjectiveTestDraft) -> some View {
        let ratio = "\(objective.rawScore)/\(max(objective.resolvedTotalQuestions, objective.rawScore))"
        let showBand = objective.bandScore.flatMap { ($0.isFinite && !objective.isSingleSection) ? $0 : nil }
        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            sheetHeader(
                title: objective.testName, placeholder: objective.skill == .listening ? "听力套题" : "阅读套题",
                focalMetric: showBand.map { String(format: "%.1f", $0) } ?? ratio,
                secondaryMetric: showBand != nil ? ratio : nil
            )
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                HStack(spacing: DS.Space.s3) {
                    Text("题号").frame(width: 48, alignment: .leading)
                    Text("作答对照").frame(maxWidth: .infinity, alignment: .leading)
                    Text("错因").frame(width: 160, alignment: .leading)
                    Text("蒙对").fixedSize().frame(width: DS.Space.compactHitSize, alignment: .center)
                }
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .frame(width: Self.sheetContentWidth, alignment: .leading)
                sheetScrollRail {
                    LazyVStack(spacing: DS.Space.s1) {
                        ForEach(Array(objective.items.enumerated()), id: \.element.id) { index, item in
                            ObjectiveQuestionCaptureRow(
                                rowIndex: index, item: item, skill: objective.skill,
                                onSelectErrorType: { selectErrorType($0, at: index) },
                                onToggleGuessed: { toggleGuessed(at: index) }
                            )
                            .equatable()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func selectErrorType(_ errorCode: String, at index: Int) {
        guard case .objectiveTest(var current) = draft,
              current.items.indices.contains(index), !current.items[index].isCorrect
        else { return }
        let normalized = PracticeDraftHelpers.trimmed(errorCode)
        current.items[index].autoErrorType = normalized
        manuallySelectedErrorTypesByQNum[current.items[index].qNum] = normalized
        draft = .objectiveTest(current)
    }

    private func toggleGuessed(at index: Int) {
        guard case .objectiveTest(var current) = draft,
              current.items.indices.contains(index), current.items[index].isCorrect
        else { return }
        manuallyToggledGuessedQNums.insert(current.items[index].qNum)
        let nextGuessed = !current.items[index].isGuessed
        current.items[index].isGuessed = nextGuessed
        let guessedCode = current.skill == .listening ? ListeningErrorType.guessedLucky.rawValue : ReadingErrorType.guessedLucky.rawValue
        current.items[index].autoErrorType = nextGuessed ? guessedCode : ""
        draft = .objectiveTest(current)
    }

    private func writingContent(_ writing: CapturedWritingDraft) -> some View {
        let minutesText = writing.durationSec > 0 ? "\(max(1, Int((Double(writing.durationSec) / 60.0).rounded()))) min" : nil
        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            sheetHeader(title: writing.testName, placeholder: "作文练习", focalMetric: "\(writing.wordCount) 词", secondaryMetric: minutesText)
            sheetScrollRail {
                VStack(alignment: .leading, spacing: DS.Space.s6) {
                    readingText(writing.promptText, font: DS.Font.readingStrong)
                    if isLoadingWritingImages {
                        ProgressView().controlSize(.small).padding(.vertical, DS.Space.s1)
                    } else if !loadedWritingImages.isEmpty {
                        VStack(alignment: .leading, spacing: DS.Space.s3) {
                            ForEach(Array(loadedWritingImages.enumerated()), id: \.offset) { _, nsImage in
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxWidth: 420, maxHeight: 180, alignment: .leading)
                                    .background(DS.Color.mediaMat)
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous))
                            }
                        }
                        .transition(.opacity)
                    } else if !Self.writingImageRefs(for: writing).isEmpty {
                        DSMediaPlaceholder(icon: .image3, message: "保存后本地缓存题图")
                    }
                    readingText(writing.essayText)
                }
            }
        }
    }

    private func speakingContent(_ speaking: CapturedSpeakingDraft) -> some View {
        let total = speaking.questions.count
        let recorded = speaking.recordedQuestionCount
        let localReady = speaking.questions.filter { speakingLocalUserAudioKeys.contains($0.normalizedMergeKey) }.count
        let qAudioCount = speaking.questions.filter(\.hasQuestionAudio).count
        let recordedText = recorded > 0
            ? (localReady >= recorded ? "已录 \(recorded) 题（本地音频已就绪）" : "已录 \(recorded) 题（保存时自动下载缓存至本地）")
            : "尚未检测到答题录音"
        let summary = ["共 \(total) 题", recordedText, qAudioCount > 0 ? "含 \(qAudioCount) 题考官原音" : nil]
            .compactMap { $0 }.joined(separator: "，")

        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            sheetHeader(
                title: speaking.topicTitle, placeholder: "口语练习", focalMetric: "\(recorded)/\(total) 题",
                secondaryMetric: SpeakingDisplayFormatting.partScopeLabel(speaking.partScope), secondaryFont: DS.Font.body
            )
            HangingIconRow(icon: .sound, iconColor: DS.Color.inkSecondary) {
                Text(summary).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline).lineLimit(2)
            }
            if speaking.questions.isEmpty {
                DSEmptyState("暂无口语题目")
            } else {
                sheetScrollRail {
                    VStack(alignment: .leading, spacing: DS.Space.s6) {
                        ForEach(Array(speaking.questions.enumerated()), id: \.offset) { idx, q in
                            speakingQuestionPreviewRow(q, fallbackIndex: idx + 1)
                        }
                    }
                }
            }
        }
    }

    private func speakingQuestionPreviewRow(_ question: CapturedSpeakingQuestionDraft, fallbackIndex: Int) -> some View {
        let key = question.normalizedMergeKey
        let hasUser = question.hasUserAudio
        let prompt = PracticeDraftHelpers.trimmed(question.examinerQuestion)
        let dur = question.userAudioDurationSec.flatMap { ($0.isFinite && $0 > 0) ? " \(AudioPlayerFormatting.formatTime($0))" : nil } ?? ""
        let userAudioLabel = hasUser ? ((speakingLocalUserAudioKeys.contains(key) ? "已缓存录音" : "已录待缓存") + dur) : "未录音"

        return HangingIconRow(icon: hasUser ? .sound : .circleEmpty, iconColor: hasUser ? DS.Color.accent : DS.Color.inkSecondary) {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    HStack(spacing: DS.Space.s2) {
                        Text("Part \(question.part)")
                        Text(question.part == 2 ? "话题卡" : "Q\(question.turnOrder > 0 ? question.turnOrder : fallbackIndex)")
                    }
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    Spacer(minLength: DS.Space.s2)
                    HStack(spacing: DS.Space.s3) {
                        if question.hasQuestionAudio {
                            HStack(spacing: DS.Space.s1) {
                                Reicon(.volumeHigh, size: .inline, color: DS.Color.inkSecondary)
                                Text(speakingLocalQuestionAudioKeys.contains(key) ? "题音已缓存" : "含题音")
                                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                            }
                        }
                        Text(userAudioLabel)
                            .font(hasUser ? DS.Font.bodyStrongTabular : DS.Font.body)
                            .foregroundStyle(hasUser ? DS.Color.ink : DS.Color.inkSecondary)
                    }
                    .fixedSize()
                }
                if !prompt.isEmpty { readingText(prompt) }
            }
        }
    }

    private func snapshotContent(_ snapshot: RawSnapshotDraft) -> some View {
        let skillLabel = Skill(rawValue: PracticeDraftHelpers.trimmed(snapshot.skillHint).lowercased())?.displayName ?? ""
        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                Text(PracticeDraftHelpers.nonEmpty(snapshot.pageTitle) ?? "页面快照")
                    .font(DS.Font.title).foregroundStyle(DS.Color.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s4)
                if !skillLabel.isEmpty { Text(skillLabel).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).fixedSize() }
            }
            DSEmptyState("原始页面快照")
        }
    }

    // MARK: - Footer Bar & Async Local SQLite Persistence

    private var footerBar: some View {
        let saveTitle = isSaving
            ? (savingStatusLabel.isEmpty ? (isUpdatingExisting ? "更新中…" : "存入中…") : savingStatusLabel)
            : (isUpdatingExisting ? "更新记录" : "存入")
        let cancelBtn = DSTextButton("取消", isDisabled: isCommittingToDatabase) {
            guard !isCommittingToDatabase else { return }
            saveTask?.cancel()
            saveTask = nil
            isSaving = false
            savingStatusLabel = ""
            onCancel()
        }
        let saveBtn = DSPrimaryButton(saveTitle, isDisabled: isSaving || isHydratingInitialState) {
            isEditingTitle = false
            persistDraft()
        }
        return HStack(alignment: .center, spacing: DS.Space.s3) {
            if let saveErrorMessage { DSInlineBanner(saveErrorMessage, icon: .warning, style: .compact) }
            Spacer(minLength: DS.Space.s2)
            if isCommittingToDatabase { cancelBtn } else { cancelBtn.keyboardShortcut(.cancelAction) }
            if isEditingTitle || isSaving || isHydratingInitialState { saveBtn } else { saveBtn.keyboardShortcut(.defaultAction) }
        }
    }

    private func persistDraft() {
        guard !isSaving, !isHydratingInitialState else { return }
        saveErrorMessage = nil
        let allowClearGuessed = hasHydratedInitialState && !manuallyToggledGuessedQNums.isEmpty
        let manualErrorOverrides = manuallySelectedErrorTypesByQNum
        let draftSnapshot = PracticeDraftHelpers.withSanitizedTitle(draft)
        let defaultLabel = isUpdatingExisting ? "更新中…" : "存入中…"
        let wasUpdating = isUpdatingExisting
        let db = databaseManager
        isSaving = true
        savingStatusLabel = defaultLabel

        saveTask?.cancel()
        saveTask = Task { @MainActor in
            defer {
                isCommittingToDatabase = false
                isSaving = false
                savingStatusLabel = ""
                saveTask = nil
            }
            let pendingLabel = await Task.detached(priority: .userInitiated) {
                Self.pendingRemoteMediaStatusLabel(for: draftSnapshot, attachmentStore: db.attachmentStore)
            }.value
            guard !Task.isCancelled else { return }
            if let pendingLabel { savingStatusLabel = pendingLabel }
            let media = Self.needsMediaBinding(for: draftSnapshot) ? await prepareMediaOutcome?(draftSnapshot) : nil
            guard !Task.isCancelled else { return }
            isCommittingToDatabase = true
            savingStatusLabel = defaultLabel
            let result = await Self.persistAndAuditDraft(
                media?.draft ?? draftSnapshot, databaseManager: db,
                allowClearGuessed: allowClearGuessed, manualErrorOverrides: manualErrorOverrides,
                wasUpdatingExisting: wasUpdating, mediaMs: media?.durationMs ?? 0,
                mediaCachedCount: media?.cachedCount ?? 0, mediaFailedCount: media?.failedCount ?? 0,
                mediaRejectedHostCount: media?.rejectedHostCount ?? 0,
                mediaWarningMessage: media?.diagnosticMessage, runContext: runContext, observabilityRecorder: observabilityRecorder
            )
            switch result {
            case .success:
                if let warning = PracticeDraftHelpers.nonEmpty(media?.diagnosticMessage) { onMediaWarning?(warning) }
                onSaved()
            case .failure(let error):
                saveErrorMessage = error.localizedDescription
                onSaveFailed?()
            }
        }
    }

    @discardableResult
    nonisolated public static func persistAndAuditDraft(
        _ finalDraft: CaptureDraft, databaseManager db: DatabaseManager,
        allowClearGuessed: Bool = false, manualErrorOverrides: [Int: String] = [:], wasUpdatingExisting: Bool = false,
        mediaMs: Double = 0, mediaCachedCount: Int = 0, mediaFailedCount: Int = 0, mediaRejectedHostCount: Int = 0,
        mediaWarningMessage: String? = nil, runContext: CaptureRunContext? = nil, observabilityRecorder: ObservabilityRecorder? = nil
    ) async -> Result<Int64, Error> {
        await Task.detached(priority: .userInitiated) {
            let meta = PracticeDraftHelpers.draftMetadata(of: finalDraft)
            let fp = PracticeDraftHelpers.nonEmpty(meta.fp) ?? (runContext?.captureFingerprint ?? "")
            let sourceUrl = PracticeDraftHelpers.nonEmpty(meta.url) ?? (runContext?.sourceUrl ?? "")
            let pageKind = KoolearnCaptureParser.canonicalPageKind(for: finalDraft, fallback: runContext?.pageKind ?? "unknown")

            var richnessBefore: Int?
            var richnessLookupError: String?
            if !fp.isEmpty {
                do { richnessBefore = try db.fetchLatestCaptureRichnessScore(forFingerprint: fp) }
                catch {
                    richnessLookupError = error.localizedDescription
                    logger.notice("Failed to fetch richness_before: \(error.localizedDescription, privacy: .public)")
                }
            }

            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let saveResult: Result<Int64, Error> = Result {
                let savedLogId = try db.saveCaptureDraft(finalDraft, allowClearGuessed: allowClearGuessed)
                if !manualErrorOverrides.isEmpty {
                    for item in try db.fetchQuestionItems(logId: savedLogId) {
                        if let code = manualErrorOverrides[item.qNum] {
                            try db.updateQuestionErrorType(questionId: item.id, errorType: code)
                        }
                    }
                }
                return savedLogId
            }
            let dbMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0

            if let recorder = observabilityRecorder {
                let audit = CaptureQualityAuditor.audit(
                    draft: finalDraft, richnessBefore: richnessBefore, failedMediaDownloads: mediaFailedCount,
                    attachmentStore: db.attachmentStore, checkLocalMediaCache: true
                )
                func saveRaw(_ label: String) -> Int64? {
                    guard let rawData = runContext?.rawPayloadData else { return nil }
                    let snap = RawSnapshotDraft(
                        sourceUrl: sourceUrl, pageTitle: meta.title, skillHint: pageKind,
                        payloadJson: KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: rawData), status: .failed
                    )
                    do { return try db.saveRawSnapshot(snap) }
                    catch {
                        let msg = error.localizedDescription
                        logger.notice("Diagnostic raw capture failed (\(label, privacy: .public)): \(msg, privacy: .public)")
                        return nil
                    }
                }
                let anomaliesJSON: String
                let resolved: (ObsCaptureOutcome, String?, String?, Int64?, [String: String]?)
                switch saveResult {
                case .failure(let err):
                    let extra = [CaptureQualityAnomaly(
                        code: "db_save_failed", severity: "error", message: "Database save failed: \(err.localizedDescription)"
                    )]
                    anomaliesJSON = KoolearnCaptureParser.mergeAnomaliesJSON(
                        audit: audit, parseDiagnostics: runContext?.parseDiagnostics ?? [], extraAnomalies: extra
                    )
                    resolved = (.incomplete, "db_save_failed", err.localizedDescription, saveRaw("save error"), nil)
                case .success(let savedLogId):
                    var extra: [CaptureQualityAnomaly] = []
                    if mediaRejectedHostCount > 0 {
                        extra.append(.init(
                            code: "media_host_rejected", severity: "error",
                            message: "\(mediaRejectedHostCount) remote media URL(s) rejected by host allowlist.",
                            details: ["rejected_count": "\(mediaRejectedHostCount)"]
                        ))
                    }
                    if let richnessLookupError {
                        extra.append(.init(
                            code: "db_richness_lookup_failed", severity: "warning",
                            message: "Failed to read prior richness score before save: \(richnessLookupError)"
                        ))
                    }
                    anomaliesJSON = KoolearnCaptureParser.mergeAnomaliesJSON(
                        audit: audit, parseDiagnostics: runContext?.parseDiagnostics ?? [], extraAnomalies: extra
                    )
                    let outcome: ObsCaptureOutcome
                    let code: String?
                    let detail: String?
                    if mediaFailedCount > 0 || mediaRejectedHostCount > 0 {
                        outcome = .mediaFailed
                        code = mediaFailedCount > 0 ? "media_download_failed" : "media_host_rejected"
                        detail = mediaWarningMessage ?? extra.first?.message
                    } else if case .snapshot = finalDraft {
                        outcome = PracticeDraftHelpers.isTerminalParseFailure(runContext) ? .parseError : .incomplete
                        code = runContext?.parseErrorCode ?? "snapshot_fallback"
                        detail = runContext?.parseErrorDetail
                    } else {
                        outcome = (richnessBefore != nil || wasUpdatingExisting) ? .upgraded : .saved
                        code = nil
                        detail = nil
                    }
                    let rawId: Int64? = if case .snapshot = finalDraft { savedLogId }
                        else if outcome.isFailure || anomaliesJSON != "[]" || audit.hasRegression { saveRaw("anomalous save") }
                        else { nil }
                    var metaDict = ["saved_log_id": "\(savedLogId)"]
                    if mediaCachedCount > 0 { metaDict["cached_media_count"] = "\(mediaCachedCount)" }
                    if mediaRejectedHostCount > 0 { metaDict["rejected_host_count"] = "\(mediaRejectedHostCount)" }
                    resolved = (outcome, code, detail, rawId, metaDict)
                }
                recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
                    draft: finalDraft, fingerprint: fp, runContext: runContext, outcome: resolved.0,
                    sourceUrlOverride: sourceUrl, pageKindOverride: pageKind, mediaMs: mediaMs, dbMs: dbMs,
                    errorCode: resolved.1, errorDetail: resolved.2, rawCaptureId: resolved.3,
                    qualityJSON: audit.qualityJSON, anomaliesJSON: anomaliesJSON,
                    richnessBefore: richnessBefore, richnessAfter: audit.richnessScore, metaExtra: resolved.4
                ))
            }
            return saveResult
        }.value
    }

    // MARK: - Unified Media Cache Resolution & Writing Image Decode

    nonisolated private static func isRemoteURLString(_ raw: String) -> Bool {
        let lower = PracticeDraftHelpers.trimmed(raw).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//")
    }

    nonisolated private static func resolvedCachedMediaURL(
        localPath: String, remoteURL: String, sourceUrl: String, attachmentStore: AttachmentStore
    ) -> URL? {
        let local = PracticeDraftHelpers.trimmed(localPath)
        if !local.isEmpty && !isRemoteURLString(local) {
            if let url = attachmentStore.existingFileURL(forRelativePath: local) { return url }
            if FileManager.default.fileExists(atPath: local) { return URL(fileURLWithPath: local) }
        }
        let remote = PracticeDraftHelpers.trimmed(remoteURL)
        guard !remote.isEmpty else { return nil }
        let normalized = KoolearnMediaDownloader.normalizedDownloadURL(from: remote, sourceUrl: sourceUrl)?.absoluteString ?? remote
        guard let rel = attachmentStore.cachedRelativePath(forRemoteURL: normalized)
            ?? (normalized != remote ? attachmentStore.cachedRelativePath(forRemoteURL: remote) : nil)
        else { return nil }
        return attachmentStore.existingFileURL(forRelativePath: rel)
    }

    nonisolated private static func writingImageRefs(for writing: CapturedWritingDraft) -> [MediaRef] {
        var refs: [MediaRef] = []
        let pLocal = PracticeDraftHelpers.trimmed(writing.imagePath)
        let pRemote = PracticeDraftHelpers.trimmed(writing.imageUrl)
        if !pLocal.isEmpty || !pRemote.isEmpty {
            refs.append((.chart, pLocal, !pRemote.isEmpty ? pRemote : (isRemoteURLString(pLocal) ? pLocal : "")))
        }
        let extraLocals = writing.extraImagePaths.map(PracticeDraftHelpers.trimmed)
        for (idx, remote) in writing.extraImageUrls.map(PracticeDraftHelpers.trimmed).filter({ !$0.isEmpty }).enumerated() {
            refs.append((.chart, idx < extraLocals.count ? extraLocals[idx] : "", remote))
        }
        for local in extraLocals where !local.isEmpty {
            if isRemoteURLString(local) { refs.append((.chart, local, local)) }
            else if !refs.contains(where: { $0.localPath == local }) { refs.append((.chart, local, "")) }
        }
        return refs
    }

    nonisolated private static func loadWritingChartBitmaps(
        for writing: CapturedWritingDraft, attachmentStore: AttachmentStore
    ) -> [DecodedPreviewBitmap] {
        var seen = Set<String>()
        return writingImageRefs(for: writing).compactMap { ref in
            guard let url = resolvedCachedMediaURL(
                localPath: ref.localPath, remoteURL: ref.remoteURL,
                sourceUrl: writing.sourceUrl, attachmentStore: attachmentStore
            ), seen.insert(url.standardizedFileURL.path).inserted else { return nil }
            return decodeBitmap(from: url)
        }
    }

    nonisolated private static func decodeBitmap(from url: URL) -> DecodedPreviewBitmap? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var logicalSize: CGSize?
        var maxPx: CGFloat = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let ph = props[kCGImagePropertyPixelHeight] as? CGFloat, pw > 0, ph > 0
        {
            maxPx = max(pw, ph)
            let dpiX = (props[kCGImagePropertyDPIWidth] as? CGFloat).flatMap { $0 > 0 ? $0 : nil } ?? 72
            let dpiY = (props[kCGImagePropertyDPIHeight] as? CGFloat).flatMap { $0 > 0 ? $0 : nil } ?? 72
            logicalSize = CGSize(width: pw / (dpiX / 72.0), height: ph / (dpiY / 72.0))
        }
        let decodeOpts = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        let thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: CGFloat(1200),
        ] as CFDictionary
        let cgImage = (maxPx > 1200 ? CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts) : nil)
            ?? CGImageSourceCreateImageAtIndex(source, 0, decodeOpts)
        return cgImage.map { .init(cgImage: $0, logicalSize: logicalSize ?? CGSize(width: $0.width, height: $0.height)) }
    }

    nonisolated private static func draftMediaRefs(for draft: CaptureDraft) -> [MediaRef] {
        switch draft {
        case .objectiveTest(let objective):
            return objective.materials.flatMap { m -> [MediaRef] in
                var list: [MediaRef] = []
                let audio = PracticeDraftHelpers.trimmed(m.audioUrl)
                if objective.skill == .listening, !audio.isEmpty { list.append((.audio, m.audioLocalPath, audio)) }
                for g in m.questionGroups {
                    let locals = g.imageLocalPaths ?? []
                    for (idx, remote) in (g.imageUrls ?? []).map(PracticeDraftHelpers.trimmed).filter({ !$0.isEmpty }).enumerated() {
                        list.append((.image, idx < locals.count ? locals[idx] : "", remote))
                    }
                }
                return list
            }
        case .writing(let writing): return writingImageRefs(for: writing).filter { !$0.remoteURL.isEmpty }
        case .speaking(let speaking):
            return speaking.questions.flatMap { q in
                [(q.questionAudioLocalPath, q.questionAudioUrl), (q.userAudioLocalPath, q.userAudioUrl)].compactMap { local, remote in
                    let r = PracticeDraftHelpers.trimmed(remote)
                    return r.isEmpty ? nil : (.audio, local, r)
                }
            }
        case .snapshot: return []
        }
    }

    nonisolated private static func needsMediaBinding(for draft: CaptureDraft) -> Bool {
        draftMediaRefs(for: draft).contains { PracticeDraftHelpers.trimmed($0.localPath).isEmpty || isRemoteURLString($0.localPath) }
    }

    nonisolated private static func pendingRemoteMediaStatusLabel(for draft: CaptureDraft, attachmentStore: AttachmentStore) -> String? {
        let sourceUrl = PracticeDraftHelpers.draftMetadata(of: draft).url
        let missing = Set(draftMediaRefs(for: draft).compactMap { ref in
            let cached = resolvedCachedMediaURL(
                localPath: ref.localPath, remoteURL: ref.remoteURL, sourceUrl: sourceUrl, attachmentStore: attachmentStore
            )
            return cached == nil ? ref.kind : nil
        })
        if missing.contains(.chart) { return "缓存图表…" }
        if missing.contains(.audio) && missing.contains(.image) { return "缓存媒体…" }
        return missing.contains(.audio) ? "缓存录音…" : (missing.contains(.image) ? "缓存题图…" : nil)
    }
}

// MARK: - Objective Question Row & Inline Editable Sheet Title

private struct ObjectiveQuestionCaptureRow: View, Equatable {
    let rowIndex: Int
    let item: CapturedQuestionDraft
    let skill: Skill
    let onSelectErrorType: (String) -> Void
    let onToggleGuessed: () -> Void

    static func == (lhs: ObjectiveQuestionCaptureRow, rhs: ObjectiveQuestionCaptureRow) -> Bool {
        lhs.rowIndex == rhs.rowIndex && lhs.item == rhs.item && lhs.skill == rhs.skill
    }

    @State private var isRowHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var normalizedErrorCode: String {
        if item.isCorrect { return item.isGuessed ? ListeningErrorType.guessedLucky.rawValue : "" }
        return PracticeDraftHelpers.nonEmpty(item.autoErrorType) ?? ListeningErrorType.needsReview.rawValue
    }

    private var errorDisplayLabel: String {
        normalizedErrorCode.isEmpty ? "" : ErrorTypeMenuBuilder.shortLabel(skill: skill, code: normalizedErrorCode)
    }

    var body: some View {
        let anim = reduceMotion ? nil : Animation.easeOut(duration: DS.Motion.select)
        HStack(alignment: .top, spacing: DS.Space.s3) {
            Text("Q\(item.qNum)").font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.ink)
                .frame(width: 48, height: DS.Font.lh20, alignment: .leading)
            answerComparison.frame(maxWidth: .infinity, alignment: .leading).animation(anim, value: item.isGuessed)
            errorTypeCell.frame(width: 160, height: DS.Font.lh20, alignment: .leading).animation(anim, value: item.isGuessed)
            guessedCell
                .frame(width: DS.Space.compactHitSize, height: DS.Font.lh20, alignment: .center)
                .animation(anim, value: item.isGuessed)
        }
        .padding(.vertical, DS.Space.s2)
        .frame(minHeight: DS.Space.listRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())
        .dsTrackHover($isRowHovered)
    }

    private var answerComparison: some View {
        let icon: ReiconName = !item.isCorrect ? .xmark : (item.isGuessed ? .messageQuestion : .check)
        let state: AnswerDiffView.State = !item.isCorrect ? .wrong : (item.isGuessed ? .guessed : .correct)
        return HStack(alignment: .top, spacing: DS.Space.s2) {
            Reicon(
                icon, size: (item.isCorrect && item.isGuessed) ? .body : .inline,
                color: (!item.isCorrect || item.isGuessed) ? DS.Color.ink : DS.Color.inkSecondary
            )
            .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
            .fixedSize()
            AnswerDiffView(
                userAnswer: item.userAnswer, correctAnswer: LegacyReviewRecovery.normalizeAnswerDisplay(item.correctAnswer), state: state
            )
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var errorTypeCell: some View {
        if !item.isCorrect {
            DesktopMenuChipTrigger(
                title: errorDisplayLabel,
                tone: ErrorTypeMenuBuilder.isUnattributed(code: normalizedErrorCode) ? .muted : .neutral,
                size: .compact, debugId: "capture.errorType.\(item.qNum)", alignment: .leading
            ) {
                ErrorTypeMenuBuilder.pickerNodes(
                    skill: skill, current: normalizedErrorCode,
                    includeGuessedLucky: false, includeClear: false, useShortTitles: true
                ) { if let selected = $0 { onSelectErrorType(selected) } }
            }
        } else if item.isGuessed {
            Text(errorDisplayLabel).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var guessedCell: some View {
        if item.isCorrect {
            let label = item.isGuessed ? "取消蒙对" : "标记蒙对"
            DSIconButton(
                .messageQuestion, label: label, tooltip: label,
                layout: .inlineSlot, isActive: item.isGuessed, action: onToggleGuessed
            )
            .intentReveal(isVisible: item.isGuessed || isRowHovered)
        } else {
            Color.clear.frame(width: DS.Space.iconSlotSize, height: DS.Font.lh20).accessibilityHidden(true)
        }
    }
}

private struct CaptureInlineEditableTitle: View {
    @Binding var text: String
    let placeholder: String
    @Binding var isEditing: Bool
    var isFocused: FocusState<Bool>.Binding
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let isEmpty = PracticeDraftHelpers.trimmed(text).isEmpty
        let displayText = isEmpty ? placeholder : text
        if isEditing {
            DSInputField(text: $text, placeholder: placeholder, size: .regular, showsFocusRing: true, onSubmit: { isEditing = false })
                .focused(isFocused)
                .frame(minWidth: 160, maxWidth: 360, alignment: .leading)
                .onChange(of: isFocused.wrappedValue) { _, focused in if !focused { isEditing = false } }
        } else {
            DSPressableButton {
                isEditing = true
                DispatchQueue.main.async { isFocused.wrappedValue = true }
            } label: { isPressed in
                let engaged = isHovered || isPressed
                let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
                HStack(alignment: .center, spacing: DS.Space.s1) {
                    Text(displayText).font(DS.Font.title).foregroundStyle(isEmpty ? DS.Color.inkSecondary : DS.Color.ink)
                        .lineLimit(1).truncationMode(.tail)
                    Reicon(.edit2, size: .body, color: engaged ? DS.Color.ink : DS.Color.inkSecondary).intentReveal(isVisible: engaged)
                }
                .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s1)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
            }
            .dsTrackHover($isHovered)
            .help("修改名称")
            .accessibilityLabel("修改名称：\(displayText)")
        }
    }
}
