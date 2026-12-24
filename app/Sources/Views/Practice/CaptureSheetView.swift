import AppKit
import Foundation
import IELTSData
import IELTSWeb
import SwiftUI

enum PracticeDraftHelpers {
    nonisolated static func draftMetadata(of draft: CaptureDraft) -> (fp: String, url: String, title: String, skill: Skill) {
        switch draft {
        case .objectiveTest(let o): (o.captureFingerprint.dsTrimmed, o.sourceUrl.dsTrimmed, o.testName, o.skill)
        case .writing(let w): (w.captureFingerprint.dsTrimmed, w.sourceUrl.dsTrimmed, w.testName, .writing)
        case .speaking(let s): (s.captureFingerprint.dsTrimmed, s.sourceUrl.dsTrimmed, s.topicTitle, .speaking)
        case .snapshot(let s): ("", s.sourceUrl.dsTrimmed, s.pageTitle, Skill(rawValue: s.skillHint.dsTrimmed.lowercased()) ?? .reading)
        }
    }

    nonisolated static func resolvedFingerprint(
        draft: CaptureDraft, fallback: String? = nil, runContext: CaptureRunContext?
    ) -> String {
        draftMetadata(of: draft).fp.dsNonEmpty ?? fallback?.dsNonEmpty ?? (runContext?.captureFingerprint ?? "")
    }

    nonisolated static func canonicalTrackingKey(for draft: CaptureDraft, fingerprint: String = "") -> String {
        let identity = CaptureCanonicalIdentity.compute(for: draft)
        if !identity.canonicalCompositeKey.isEmpty {
            return identity.canonicalCompositeKey
        }
        if let authKey = identity.authoritativeRecordKey, !authKey.isEmpty {
            return authKey
        }
        if !identity.canonicalFingerprint.isEmpty {
            return identity.canonicalFingerprint
        }
        let fp = fingerprint.dsTrimmed
        if !fp.isEmpty {
            return CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: fp)
                ?? CaptureCanonicalIdentity.normalizeFingerprint(fp)
        }
        let url = identity.canonicalSourceURL
        return url.isEmpty ? "" : "url:\(url)"
    }

    nonisolated static func resolvedOuterFingerprint(runContext: CaptureRunContext?) -> String? {
        if let explicit = runContext?.parseMeta["outer_fingerprint"]?.dsNonEmpty { return explicit }
        if let explicit = runContext?.parseMeta["resolved_outer_fingerprint"]?.dsNonEmpty { return explicit }
        guard let data = runContext?.rawPayloadData, !data.isEmpty else { return nil }
        return extractJSONStringField("source_fingerprint", from: data)
    }

    nonisolated private static func extractJSONStringField(_ field: String, from data: Data) -> String? {
        let needle = Array("\"\(field)\"".utf8)
        guard !needle.isEmpty, data.count > needle.count + 4 else { return nil }
        return data.withUnsafeBytes { rawBuf -> String? in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let count = bytes.count
            let limit = min(count, 4096)
            func scan(rangeEnd: Int) -> String? {
                var i = 0
                let maxStart = rangeEnd - needle.count
                guard maxStart >= 0 else { return nil }
                while i <= maxStart {
                    if bytes[i] == needle[0] {
                        var matched = true
                        for j in 1..<needle.count where bytes[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        if matched {
                            var k = i + needle.count
                            while k < count && (bytes[k] == 0x20 || bytes[k] == 0x09 || bytes[k] == 0x0A || bytes[k] == 0x0D) { k += 1 }
                            guard k < count, bytes[k] == 0x3A else { i += 1; continue } // ':'
                            k += 1
                            while k < count && (bytes[k] == 0x20 || bytes[k] == 0x09 || bytes[k] == 0x0A || bytes[k] == 0x0D) { k += 1 }
                            guard k < count, bytes[k] == 0x22 else { i += 1; continue } // '"'
                            k += 1
                            let valStart = k
                            var escaped = false
                            while k < count {
                                let b = bytes[k]
                                if escaped { escaped = false; k += 1; continue }
                                if b == 0x5C { escaped = true; k += 1; continue }
                                if b == 0x22 { break }
                                k += 1
                            }
                            guard k < count, k > valStart else { return nil }
                            let slice = Data(bytes[valStart..<k])
                            if let str = String(data: slice, encoding: .utf8)?.dsNonEmpty {
                                return str.replacingOccurrences(of: "\\/", with: "/")
                            }
                            return nil
                        }
                    }
                    i += 1
                }
                return nil
            }
            if let fast = scan(rangeEnd: limit) { return fast }
            return limit < count ? scan(rangeEnd: count) : nil
        }
    }

    nonisolated static func settingTitle(_ title: String, on draft: CaptureDraft) -> CaptureDraft {
        switch draft {
        case .objectiveTest(var o):
            o.testName = title
            return .objectiveTest(o)
        case .writing(var w):
            w.testName = title
            return .writing(w)
        case .speaking(var s):
            s.topicTitle = title
            return .speaking(s)
        case .snapshot:
            return draft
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
        let fallback: String = switch draft {
        case .objectiveTest(let o): o.skill == .listening ? "IELTS Listening" : "IELTS Reading"
        case .writing: "IELTS Writing"
        case .speaking: "IELTS Speaking"
        case .snapshot: ""
        }
        guard !fallback.isEmpty else { return draft }
        return settingTitle(draftMetadata(of: draft).title.dsNonEmpty ?? fallback, on: draft)
    }

    nonisolated static func targetTable(for draft: CaptureDraft) -> String {
        switch draft {
        case .objectiveTest: return "practice_logs"
        case .writing: return "writing_submissions"
        case .speaking: return "speaking_sessions"
        case .snapshot: return "raw_captures"
        }
    }

    nonisolated static func makeCaptureRunDraft(
        draft: CaptureDraft? = nil, fingerprint: String, runContext: CaptureRunContext?, outcome: ObsCaptureOutcome,
        sourceUrlOverride: String? = nil, pageKindOverride: String? = nil,
        mediaMs: Double = 0, dbMs: Double = 0,
        errorCode: String? = nil, errorDetail: String? = nil, rawCaptureId: Int64? = nil,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaExtra: [String: String]? = nil,
        savedLogID: Int64? = nil, targetTable: String? = nil,
        attemptGroupIDOverride: String? = nil, parseSourceOverride: String? = nil
    ) -> ObsCaptureRunDraft {
        let sourceUrl = sourceUrlOverride ?? draft.flatMap { draftMetadata(of: $0).url.dsNonEmpty } ?? (runContext?.sourceUrl ?? "")
        let pageKind = pageKindOverride ?? draft.map {
            KoolearnCaptureParser.canonicalPageKind(for: $0, fallback: runContext?.pageKind ?? "unknown")
        } ?? (runContext?.pageKind ?? "unknown")
        let resolvedAttemptGroupID = attemptGroupIDOverride?.dsNonEmpty ?? runContext?.attemptGroupID
        let resolvedParseSource = parseSourceOverride?.dsNonEmpty ?? runContext?.parseSource
        let resolvedTargetTable = targetTable?.dsNonEmpty ?? (savedLogID != nil ? draft.map(Self.targetTable(for:)) : nil)
        var mergedExtra = metaExtra ?? [:]
        for redundantKey in ["attempt_group_id", "parse_source", "saved_log_id", "target_table"] {
            mergedExtra.removeValue(forKey: redundantKey)
        }
        let metaJSON: String? = if let runContext {
            runContext.makeMetaJSON(extra: mergedExtra)
        } else {
            ObsCompactJSON.encodeDictionary(mergedExtra)
        }
        return ObsCaptureRunDraft(
            runId: runContext?.runId ?? UUID().uuidString.lowercased(),
            sourceUrl: sourceUrl, pageKind: pageKind, captureFingerprint: fingerprint.isEmpty ? nil : fingerprint,
            outcome: outcome, parseMs: runContext?.parseMs ?? 0,
            mediaMs: mediaMs, dbMs: dbMs, payloadBytes: runContext?.payloadBytes ?? 0,
            errorCode: errorCode, errorDetail: errorDetail, rawCaptureId: rawCaptureId,
            qualityJSON: qualityJSON, anomaliesJSON: anomaliesJSON,
            richnessBefore: richnessBefore, richnessAfter: richnessAfter, metaJSON: metaJSON,
            savedLogID: savedLogID, targetTable: resolvedTargetTable,
            attemptGroupID: resolvedAttemptGroupID, parseSource: resolvedParseSource
        )
    }
}

public struct CaptureSheetView: View {
    nonisolated private static let logger = ObsLog.logger(category: "CaptureSheetView")
    private static let sheetWidth: CGFloat = 680
    private static var sheetContentWidth: CGFloat { sheetWidth - DS.Space.s9 * 2 }

    private enum MediaRefKind: Hashable { case chart, audio, image }
    private typealias MediaRef = (kind: MediaRefKind, localPath: String, remoteURL: String)

    private let databaseManager: DatabaseManager
    private let observabilityRecorder: ObservabilityRecorder?
    private let runContext: CaptureRunContext?
    private let priorRichnessLookupError: String?
    private let prepareMediaOutcome: (@Sendable (CaptureDraft) async -> KoolearnMediaDownloader.MediaCacheOutcome)?
    private let onMediaWarning: ((String) -> Void)?
    private let onSaveFailed: (() -> Void)?
    private let onSaved: (CaptureDraft) -> Void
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
    @State private var hydrationWarningMessage: String?
    @State private var isEditingTitle = false
    @State private var showOnlyAttentionItems = false
    @State private var isSnapshotSourceExpanded = false
    @State private var loadedWritingImages: [NSImage] = []
    @State private var isLoadingWritingImages: Bool
    @State private var hasWritingImageRefs: Bool
    @State private var speakingLocalUserAudioKeys: Set<String> = []
    @State private var speakingLocalQuestionAudioKeys: Set<String> = []
    @FocusState private var isTitleFocused: Bool

    public init(
        draft: CaptureDraft, databaseManager: DatabaseManager,
        observabilityRecorder: ObservabilityRecorder? = nil, runContext: CaptureRunContext? = nil,
        priorRichnessLookupError: String? = nil,
        prepareDraftForSaveWithOutcome: (@Sendable (CaptureDraft) async -> KoolearnMediaDownloader.MediaCacheOutcome)? = nil,
        onMediaWarning: ((String) -> Void)? = nil, onSaveFailed: (() -> Void)? = nil,
        onSaved: @escaping (CaptureDraft) -> Void, onCancel: @escaping () -> Void
    ) {
        self._draft = State(initialValue: draft)
        let needsHydration = if case .objectiveTest = draft { true } else { false }
        let initialWritingImages = if case .writing(let w) = draft { !Self.writingImageRefs(for: w).isEmpty } else { false }
        self._isHydratingInitialState = State(initialValue: needsHydration)
        self._hasHydratedInitialState = State(initialValue: !needsHydration)
        self._isLoadingWritingImages = State(initialValue: initialWritingImages)
        self._hasWritingImageRefs = State(initialValue: initialWritingImages)
        self.databaseManager = databaseManager
        self.observabilityRecorder = observabilityRecorder
        self.runContext = runContext
        self.priorRichnessLookupError = priorRichnessLookupError
        self.prepareMediaOutcome = prepareDraftForSaveWithOutcome
        self.onMediaWarning = onMediaWarning
        self.onSaveFailed = onSaveFailed
        self.onSaved = onSaved
        self.onCancel = onCancel
    }

    private var captureEntityId: String {
        PracticeDraftHelpers.resolvedFingerprint(draft: draft, runContext: runContext).dsNonEmpty
            ?? KoolearnCaptureParser.canonicalPageKind(for: draft, fallback: runContext?.pageKind ?? "unknown")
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
        .obsScreen("practice.capture_sheet")
        .overlay(alignment: .top) { DSIndeterminateHairline(isActive: isSaving || isHydratingInitialState) }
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

    nonisolated public static func lookupActivePersistedMatch(
        for draft: CaptureDraft, fingerprint: String, db: DatabaseManager, kind: String,
        observabilityRecorder: ObservabilityRecorder? = nil
    ) -> PersistedCaptureRichness? {
        do {
            guard let persisted = try db.fetchPersistedCaptureRichness(
                forFingerprint: fingerprint, fallbackDraft: draft
            ), !persisted.isArchivedMatch else {
                return nil
            }
            return persisted
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            logger.notice("\(kind, privacy: .public) canonical lookup failed: \(detail, privacy: .public)")
            observabilityRecorder?.recordErrorAndRecovery(
                category: .database,
                source: "capture_sheet",
                code: "canonical_lookup_failed",
                message: detail,
                extra: [
                    "kind": kind.lowercased(),
                    "fingerprint": fingerprint,
                ]
            )
            return nil
        }
    }

    @MainActor
    private func prepareInitialSheetData() async {
        let initialDraft = draft
        let db = databaseManager
        let store = db.attachmentStore
        let recorder = observabilityRecorder
        let fp = PracticeDraftHelpers.draftMetadata(of: initialDraft).fp

        switch initialDraft {
        case .objectiveTest(let objective):
            if objective.items.isEmpty {
                observabilityRecorder?.recordEdgeState(
                    kind: .capturePartial, screen: "capture_sheet", detail: "objective_zero_items",
                    extra: ["skill": objective.skill.rawValue]
                )
            }
            let lookup = await Task.detached(priority: .userInitiated) {
                Result<[Int: Bool]?, Error> {
                    if let persisted = try db.fetchPersistedCaptureRichness(
                        forFingerprint: fp, fallbackDraft: initialDraft
                    ) {
                        guard !persisted.isArchivedMatch else { return nil }
                        if let logId = persisted.matchedRecordId {
                            let items = try db.fetchQuestionItems(logId: logId)
                            var map = [Int: Bool](minimumCapacity: items.count)
                            for item in items { map[item.qNum] = item.isGuessed }
                            return map
                        }
                    }
                    guard !fp.isEmpty else { return nil }
                    return try db.fetchExistingGuessedMap(forFingerprint: fp)
                }
            }.value
            guard !Task.isCancelled else { return }
            switch lookup {
            case .success(let existingGuessed):
                if let existingGuessed {
                    isUpdatingExisting = true
                    observabilityRecorder?.recordEdgeState(
                        kind: .captureDuplicate, screen: "capture_sheet", detail: "existing_record_upgrade"
                    )
                    applyHydratedGuessedMap(existingGuessed)
                }
                hydrationWarningMessage = nil
                hasHydratedInitialState = true
            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                Self.logger.warning("Objective guessed-map hydration failed: \(detail, privacy: .public)")
                observabilityRecorder?.recordUIEvent(
                    type: .uiError, entityType: "capture_sheet", entityId: "hydrate_guessed_map_failed",
                    meta: ["source_module": "capture_sheet", "source": "capture_sheet", "message": detail]
                )
                hydrationWarningMessage = "未能读取已有蒙对记录，将按本次页面结果保存"
                hasHydratedInitialState = false
            }
            isHydratingInitialState = false

        case .writing(let writing):
            if writing.essayText.dsTrimmed.isEmpty {
                observabilityRecorder?.recordEdgeState(
                    kind: .capturePartial, screen: "capture_sheet", detail: "writing_empty_essay"
                )
            }
            let shouldDecodeBitmaps = hasWritingImageRefs
            let prepared = await Task.detached(priority: .userInitiated) {
                (
                    Self.lookupActivePersistedMatch(
                        for: initialDraft, fingerprint: fp, db: db, kind: "Writing", observabilityRecorder: recorder
                    ) != nil,
                    shouldDecodeBitmaps ? Self.loadWritingChartBitmaps(for: writing, attachmentStore: store) : []
                )
            }.value
            guard !Task.isCancelled else { return }
            isUpdatingExisting = prepared.0
            if prepared.0 {
                observabilityRecorder?.recordEdgeState(
                    kind: .captureDuplicate, screen: "capture_sheet", detail: "existing_record_upgrade"
                )
            }
            loadedWritingImages = prepared.1.map { NSImage(cgImage: $0.cgImage, size: $0.logicalSize) }
            isLoadingWritingImages = false

        case .speaking(let speaking):
            if speaking.questions.isEmpty {
                observabilityRecorder?.recordEdgeState(
                    kind: .capturePartial, screen: "capture_sheet", detail: "speaking_zero_questions"
                )
            }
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
                    Self.lookupActivePersistedMatch(
                        for: initialDraft, fingerprint: fp, db: db, kind: "Speaking", observabilityRecorder: recorder
                    ) != nil,
                    cachedKeys { ($0.userAudioLocalPath, $0.userAudioUrl) },
                    cachedKeys { ($0.questionAudioLocalPath, $0.questionAudioUrl) }
                )
            }.value
            guard !Task.isCancelled else { return }
            isUpdatingExisting = prepared.0
            if prepared.0 {
                observabilityRecorder?.recordEdgeState(
                    kind: .captureDuplicate, screen: "capture_sheet", detail: "existing_record_upgrade"
                )
            }
            speakingLocalUserAudioKeys = prepared.1
            speakingLocalQuestionAudioKeys = prepared.2

        case .snapshot:
            observabilityRecorder?.recordEdgeState(
                kind: .capturePartial, screen: "capture_sheet", detail: "raw_snapshot_fallback"
            )
        }
    }

    private static func setGuessed(_ isGuessed: Bool, on item: inout CapturedQuestionDraft, skill: Skill) {
        item.isGuessed = isGuessed
        item.autoErrorType = isGuessed
            ? (skill == .listening ? ListeningErrorType.guessedLucky.rawValue : ReadingErrorType.guessedLucky.rawValue) : ""
    }

    private func applyHydratedGuessedMap(_ existingGuessed: [Int: Bool]) {
        guard case .objectiveTest(var current) = draft else { return }
        for idx in current.items.indices where current.items[idx].isCorrect {
            let qNum = current.items[idx].qNum
            guard !manuallyToggledGuessedQNums.contains(qNum), let wasGuessed = existingGuessed[qNum] else { continue }
            Self.setGuessed(wasGuessed, on: &current.items[idx], skill: current.skill)
        }
        draft = .objectiveTest(current)
    }

    private func draftTitleBinding(fallback: String) -> Binding<String> {
        Binding(
            get: { PracticeDraftHelpers.draftMetadata(of: draft).title.dsNonEmpty ?? fallback },
            set: {
                saveErrorMessage = nil
                draft = PracticeDraftHelpers.settingTitle($0, on: draft)
            }
        )
    }

    @ViewBuilder
    private var updateStatusBadge: some View {
        if isHydratingInitialState {
            Text("正在核对已有蒙对记录…")
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
        } else if isUpdatingExisting {
            HStack(spacing: DS.Space.s1) {
                Reicon(.infoCircle3, size: .inline, color: DS.Color.accent)
                Text("已存在同场记录，将合并升级")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.accent)
                    .lineLimit(1)
            }
        }
    }

    private func recordTitleEdit(before: String, after: String, cancelled: Bool, trigger: String) {
        let cappedBefore = ObsSanitizer.capLearningContent(before, maxLength: 500)
        let cappedAfter = ObsSanitizer.capLearningContent(after, maxLength: 500)
        if cancelled {
            observabilityRecorder?.recordInputEvent(
                surface: "practice.capture_sheet",
                fieldName: "capture_title",
                action: "cancel",
                contentText: cappedAfter,
                previousText: cappedBefore,
                entityType: "capture",
                entityId: captureEntityId,
                trigger: trigger,
                outcome: "cancelled"
            )
        } else if cappedAfter != cappedBefore {
            observabilityRecorder?.recordInputEvent(
                surface: "practice.capture_sheet",
                fieldName: "capture_title",
                action: "submit",
                contentText: cappedAfter,
                previousText: cappedBefore,
                entityType: "capture",
                entityId: captureEntityId,
                trigger: trigger,
                outcome: "committed"
            )
        }
    }

    private func sheetHeader(
        title: String, placeholder: String, focalMetric: String,
        secondaryMetric: String? = nil, secondaryFont: Font = DS.Font.bodyTabular
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
            CaptureInlineEditableTitle(
                text: draftTitleBinding(fallback: title), placeholder: placeholder,
                isEditing: $isEditingTitle, isFocused: $isTitleFocused,
                onEditFinished: { before, after, cancelled, trigger in
                    recordTitleEdit(before: before, after: after, cancelled: cancelled, trigger: trigger)
                }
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
        var correctCount = 0
        var guessedCount = 0
        for item in objective.items where item.isCorrect {
            correctCount += 1
            if item.isGuessed { guessedCount += 1 }
        }
        let wrongCount = objective.items.count - correctCount
        let attentionCount = wrongCount + guessedCount
        let canFilterAttention = !objective.items.isEmpty && attentionCount > 0 && objective.items.count > attentionCount
        let displayedItems: [(offset: Int, element: CapturedQuestionDraft)] = (showOnlyAttentionItems && canFilterAttention)
            ? objective.items.enumerated().filter { !$0.element.isCorrect || $0.element.isGuessed }
            : Array(objective.items.enumerated())
        let modeText = objective.isSingleSection ? "单节练习" : CanonicalTestIdentity.mockDisplayLabel
        let breakdownSummary: String = objective.items.isEmpty
            ? "\(objective.skill.displayName) · \(modeText)"
            : (["\(objective.skill.displayName) · \(modeText)", "答对 \(correctCount)", "错题 \(wrongCount)"]
                + (guessedCount > 0 ? ["蒙对 \(guessedCount)"] : [])).joined(separator: " · ")

        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                sheetHeader(
                    title: objective.testName, placeholder: objective.skill == .listening ? "听力套题" : "阅读套题",
                    focalMetric: showBand.map { String(format: "%.1f", $0) } ?? ratio,
                    secondaryMetric: showBand != nil ? ratio : nil
                )
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text(breakdownSummary).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: DS.Space.s2)
                    if canFilterAttention {
                        DSTextButton(
                            showOnlyAttentionItems ? "显示全部 (\(objective.items.count))" : "仅看错题与蒙对 (\(attentionCount))",
                            muted: !showOnlyAttentionItems, tabular: true, flushRail: .trailing, slotHeight: DS.Font.lh20,
                            tooltip: showOnlyAttentionItems ? "切换回显示全部题目" : "仅筛选错题与蒙对题以便快速核对"
                        ) {
                            let nextValue = !showOnlyAttentionItems
                            showOnlyAttentionItems = nextValue
                            observabilityRecorder?.recordClick(
                                controlId: "capture_filter_attention",
                                surface: "practice.capture_sheet",
                                entityType: "capture",
                                entityId: captureEntityId,
                                meta: [
                                    "show_only_attention": nextValue ? "true" : "false",
                                    "attention_count": "\(attentionCount)",
                                    "total_count": "\(objective.items.count)",
                                ]
                            )
                        }
                        .obsSkipAutoClick(true)
                        .fixedSize()
                    }
                }
                if isHydratingInitialState || isUpdatingExisting { updateStatusBadge }
            }
            if objective.items.isEmpty {
                DSEmptyState(
                    "未解析到逐题作答明细",
                    detail: "仍可直接存入本次成绩，或取消后等待页面结果加载完成再重试抓取",
                    icon: .infoCircle3, layout: .compact
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    HStack(spacing: DS.Space.s3) {
                        Text("题号").frame(width: 48, alignment: .leading)
                        Text("作答对照").frame(maxWidth: .infinity, alignment: .leading)
                        Text("错因").frame(width: 160, alignment: .leading)
                            .help("为错题预选错因分类，存入后仍可在复盘页修改")
                        Text("蒙对").fixedSize().frame(width: DS.Space.compactHitSize, alignment: .center)
                            .help("将凭运气答对的题标为蒙对，复盘时会纳入重点验收")
                    }
                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                    .frame(width: Self.sheetContentWidth, alignment: .leading)
                    if displayedItems.isEmpty {
                        DSEmptyState("当前筛选无错题或蒙对项", actionTitle: "显示全部", layout: .compact) {
                            showOnlyAttentionItems = false
                            observabilityRecorder?.recordClick(
                                controlId: "capture_filter_show_all",
                                surface: "practice.capture_sheet",
                                entityType: "capture",
                                entityId: captureEntityId,
                                meta: [
                                    "show_only_attention": "false",
                                    "source": "empty_filter_state",
                                ]
                            )
                        }
                        .obsSkipAutoClick(true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        sheetScrollRail {
                            LazyVStack(spacing: DS.Space.s1) {
                                ForEach(displayedItems, id: \.element.id) { index, item in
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
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onChange(of: canFilterAttention) { _, canFilter in
            if !canFilter && showOnlyAttentionItems { showOnlyAttentionItems = false }
        }
    }

    private func selectErrorType(_ errorCode: String, at index: Int) {
        guard case .objectiveTest(var current) = draft,
              current.items.indices.contains(index), !current.items[index].isCorrect
        else { return }
        saveErrorMessage = nil
        let item = current.items[index]
        let previousRaw = item.autoErrorType.dsTrimmed
        let normalized = errorCode.dsTrimmed
        current.items[index].autoErrorType = normalized
        manuallySelectedErrorTypesByQNum[item.qNum] = normalized
        draft = .objectiveTest(current)
        if normalized != previousRaw {
            observabilityRecorder?.recordInputEvent(
                surface: "practice.capture_sheet",
                fieldName: "error_type",
                action: "select",
                contentText: normalized,
                previousText: previousRaw,
                entityType: "capture_question",
                entityId: "\(captureEntityId)#q\(item.qNum)",
                trigger: "capture_sheet_menu",
                outcome: "selected",
                meta: [
                    "q_num": "\(item.qNum)",
                    "part": "\(item.part)",
                    "skill": current.skill.rawValue,
                ]
            )
        }
    }

    private func toggleGuessed(at index: Int) {
        guard case .objectiveTest(var current) = draft,
              current.items.indices.contains(index), current.items[index].isCorrect
        else { return }
        saveErrorMessage = nil
        let item = current.items[index]
        let wasGuessed = item.isGuessed
        let nextGuessed = !wasGuessed
        manuallyToggledGuessedQNums.insert(item.qNum)
        Self.setGuessed(nextGuessed, on: &current.items[index], skill: current.skill)
        if showOnlyAttentionItems {
            let remainingAttention = current.items.filter { !$0.isCorrect || $0.isGuessed }.count
            if remainingAttention == 0 || remainingAttention >= current.items.count {
                showOnlyAttentionItems = false
            }
        }
        draft = .objectiveTest(current)
        observabilityRecorder?.recordInputEvent(
            surface: "practice.capture_sheet",
            fieldName: "is_guessed",
            action: "toggle",
            contentText: nextGuessed ? "true" : "false",
            previousText: wasGuessed ? "true" : "false",
            entityType: "capture_question",
            entityId: "\(captureEntityId)#q\(item.qNum)",
            trigger: "capture_sheet_button",
            outcome: "toggled",
            meta: [
                "q_num": "\(item.qNum)",
                "part": "\(item.part)",
                "skill": current.skill.rawValue,
            ]
        )
    }

    private func writingContent(_ writing: CapturedWritingDraft) -> some View {
        let minutesText = writing.durationSec > 0 ? "\(max(1, Int((Double(writing.durationSec) / 60.0).rounded()))) min" : nil
        let isMockWriting = CanonicalTestIdentity.isMockWriting(
            isMockHint: writing.isMock, sourceUrl: writing.sourceUrl, captureFingerprint: writing.captureFingerprint
        )
        let taskLabel = isMockWriting
            ? "\(CanonicalTestIdentity.mockDisplayLabel) · \(writing.taskType.displayName)"
            : writing.taskType.displayName
        let recommendedWords = writing.taskType == .task1 ? 150 : 250
        let wordThresholdText = writing.wordCount >= recommendedWords
            ? "已达 \(recommendedWords) 词建议线"
            : "距 \(recommendedWords) 词建议线差 \(recommendedWords - writing.wordCount) 词"
        let promptText = writing.promptText.dsTrimmed
        let essayText = writing.essayText.dsTrimmed

        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                sheetHeader(title: writing.testName, placeholder: "作文练习", focalMetric: "\(writing.wordCount) 词", secondaryMetric: minutesText)
                Text("\(taskLabel) · \(wordThresholdText)")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineLimit(1)
                if isUpdatingExisting {
                    updateStatusBadge
                }
            }
            sheetScrollRail {
                VStack(alignment: .leading, spacing: DS.Space.s6) {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        Text("题目要求").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
                        if promptText.isEmpty {
                            Text("未识别到题干文本").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        } else {
                            readingText(promptText, font: DS.Font.readingStrong)
                        }
                    }
                    if isLoadingWritingImages {
                        DSSkeletonBar(width: 360, height: 140, cornerRadius: DS.Radius.r12)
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
                    } else if hasWritingImageRefs {
                        DSMediaPlaceholder(message: "保存后本地缓存题图")
                    }
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        Text("作文正文").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
                        if essayText.isEmpty {
                            DSInlineBanner("未识别到作文正文，仍可存入或取消后回到页面重试抓取", icon: .warning, style: .compact)
                        } else {
                            readingText(essayText)
                        }
                    }
                }
            }
        }
    }

    private func speakingContent(_ speaking: CapturedSpeakingDraft) -> some View {
        let total = speaking.questions.count
        let recorded = speaking.recordedQuestionCount
        var localReady = 0
        var qAudioCount = 0
        for q in speaking.questions {
            if speakingLocalUserAudioKeys.contains(q.normalizedMergeKey) { localReady += 1 }
            if q.hasQuestionAudio { qAudioCount += 1 }
        }
        let recordedText = recorded > 0
            ? (localReady >= recorded ? "已录 \(recorded) 题（本地音频已就绪）" : "已录 \(recorded) 题（保存时自动下载缓存至本地）")
            : "尚未检测到答题录音"
        let summary = ["共 \(total) 题", recordedText, qAudioCount > 0 ? "含 \(qAudioCount) 题考官原音" : nil]
            .compactMap { $0 }.joined(separator: "，")

        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                sheetHeader(
                    title: speaking.topicTitle, placeholder: "口语练习", focalMetric: "\(recorded)/\(total) 题",
                    secondaryMetric: SpeakingDisplayFormatting.partScopeLabel(
                        speaking.partScope, coveredParts: Set(speaking.questions.map(\.part).filter { (1...3).contains($0) })
                    ),
                    secondaryFont: DS.Font.body
                )
                if isUpdatingExisting {
                    updateStatusBadge
                }
            }
            HangingIconRow(icon: .sound, iconColor: DS.Color.inkSecondary) {
                Text(summary).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline).lineLimit(2)
            }
            if speaking.questions.isEmpty {
                DSEmptyState(
                    "未识别到口语题目",
                    detail: "请确认当前页面已展开口语测评或答题记录后再尝试重新抓取",
                    icon: .sound
                )
            } else {
                sheetScrollRail {
                    LazyVStack(alignment: .leading, spacing: DS.Space.s6) {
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
        let prompt = question.examinerQuestion.dsTrimmed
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
                if !prompt.isEmpty {
                    readingText(prompt)
                } else {
                    Text("题干未加载，保留音频记录").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                }
            }
        }
    }

    private func snapshotContent(_ snapshot: RawSnapshotDraft) -> some View {
        let skillLabel = Skill(rawValue: snapshot.skillHint.dsTrimmed.lowercased())?.displayName ?? ""
        let payloadKB = max(1, (snapshot.payloadJson.utf8.count + 512) / 1024)
        let hostPath: String = {
            guard let url = URL(string: snapshot.sourceUrl.dsTrimmed) else { return snapshot.sourceUrl.dsTrimmed }
            let host = url.host ?? ""
            return host.isEmpty ? snapshot.sourceUrl.dsTrimmed : "\(host)\(url.path)"
        }()
        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                Text(snapshot.pageTitle.dsNonEmpty ?? "页面快照")
                    .font(DS.Font.title).foregroundStyle(DS.Color.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s4)
                if !skillLabel.isEmpty { Text(skillLabel).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).fixedSize() }
            }
            DSEmptyState(
                "未自动匹配到标准题型结构",
                detail: "存入原始页面快照不会影响已有成绩，可在本地 AI Agent 中分析页面结构并恢复数据。",
                icon: .infoCircle3,
                layout: .compact
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            DSInlineDisclosure(
                "查看快照来源信息",
                trailingSummary: "\(payloadKB) KB",
                isExpanded: Binding(
                    get: { isSnapshotSourceExpanded },
                    set: { next in
                        guard next != isSnapshotSourceExpanded else { return }
                        isSnapshotSourceExpanded = next
                        observabilityRecorder?.recordClick(
                            controlId: "capture_snapshot_source_disclosure",
                            surface: "practice.capture_sheet",
                            entityType: "capture_snapshot",
                            entityId: captureEntityId,
                            meta: [
                                "expanded": next ? "true" : "false",
                                "payload_kb": "\(payloadKB)",
                            ]
                        )
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    if !hostPath.isEmpty {
                        Text("来源页面：\(hostPath)")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Text("原始数据体积：约 \(payloadKB) KB（仅存本地数据库，不上传云端）")
                        .font(DS.Font.bodyTabular)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
                .padding(.top, DS.Space.s1)
            }
            .obsSkipAutoClick(true)
        }
    }

    private var footerBar: some View {
        let idleSaveTitle = saveErrorMessage != nil
            ? (isUpdatingExisting ? "重试更新" : "重试存入")
            : (isUpdatingExisting ? "更新记录" : "存入")
        let saveTitle = isSaving
            ? (savingStatusLabel.isEmpty ? (isUpdatingExisting ? "更新中…" : "存入中…") : savingStatusLabel)
            : idleSaveTitle
        let cancelBtn = DSTextButton("取消", isDisabled: isCommittingToDatabase) {
            guard !isCommittingToDatabase else { return }
            let pageKind = KoolearnCaptureParser.canonicalPageKind(for: draft, fallback: runContext?.pageKind ?? "unknown")
            let fp = PracticeDraftHelpers.resolvedFingerprint(draft: draft, runContext: runContext)
            observabilityRecorder?.recordOptimisticUpdate(
                action: "capture_dismiss", entityType: "capture", entityId: fp.dsNonEmpty ?? pageKind,
                outcome: .superseded, extra: ["was_saving": isSaving ? "1" : "0"]
            )
            if let err = saveErrorMessage {
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .database, source: "capture_sheet", code: "capture_save_failed",
                    message: err, recovery: .dismiss
                )
            }
            saveTask?.cancel()
            saveTask = nil
            isSaving = false
            savingStatusLabel = ""
            onCancel()
        }
        .obsControlId("capture_cancel")
        let saveBtn = DSPrimaryButton(saveTitle, isDisabled: isSaving || isHydratingInitialState) {
            isEditingTitle = false
            persistDraft()
        }
        .obsControlId("capture_save")
        return HStack(alignment: .center, spacing: DS.Space.s3) {
            if let saveErrorMessage {
                DSInlineBanner(saveErrorMessage, icon: .warning, style: .compact)
            } else if let hydrationWarningMessage {
                DSInlineBanner(hydrationWarningMessage, icon: .warning, style: .compact)
            }
            Spacer(minLength: DS.Space.s2)
            if isCommittingToDatabase { cancelBtn } else { cancelBtn.keyboardShortcut(.cancelAction) }
            if isEditingTitle || isSaving || isHydratingInitialState { saveBtn } else { saveBtn.keyboardShortcut(.defaultAction) }
        }
    }

    private func persistDraft() {
        guard !isSaving, !isHydratingInitialState else { return }
        let priorError = saveErrorMessage
        saveErrorMessage = nil
        let allowClearGuessed = hasHydratedInitialState && !manuallyToggledGuessedQNums.isEmpty
        let manualErrorOverrides = manuallySelectedErrorTypesByQNum
        let draftSnapshot = PracticeDraftHelpers.withSanitizedTitle(draft)
        let defaultLabel = isUpdatingExisting ? "更新中…" : "存入中…"
        let wasUpdating = isUpdatingExisting
        let db = databaseManager
        let pageKind = KoolearnCaptureParser.canonicalPageKind(for: draftSnapshot, fallback: runContext?.pageKind ?? "unknown")
        let fp = PracticeDraftHelpers.resolvedFingerprint(draft: draftSnapshot, runContext: runContext)
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let traceSpan = observabilityRecorder?.startTrace(
            name: "capture_sheet_save", kind: .captureStage, metricName: ObsPerfMetricName.captureTotalMs,
            attributes: ["page_kind": pageKind, "updating": wasUpdating ? "1" : "0"], persistPerfSample: true
        )
        if let priorError {
            observabilityRecorder?.recordErrorAndRecovery(
                category: .database, source: "capture_sheet", code: "capture_save_failed",
                message: priorError, recovery: .retry, trace: traceSpan?.context
            )
        }
        isSaving = true
        savingStatusLabel = defaultLabel

        saveTask?.cancel()
        saveTask = Task { @MainActor in
            var spanEnded = false
            defer {
                if !spanEnded { _ = traceSpan?.end(status: .cancelled) }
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
            let needsMedia = Self.needsMediaBinding(for: draftSnapshot)
            if needsMedia, let observabilityRecorder {
                KoolearnMediaDownloader.configureObservabilityRecorder(observabilityRecorder)
            }
            let media = needsMedia ? await prepareMediaOutcome?(draftSnapshot) : nil
            guard !Task.isCancelled else { return }
            if let media, media.failedCount > 0 || media.rejectedHostCount > 0 {
                observabilityRecorder?.recordEdgeState(
                    kind: .mediaFallback, screen: "capture_sheet", detail: "media_partial_cache", trace: traceSpan?.context
                )
            }
            isCommittingToDatabase = true
            savingStatusLabel = defaultLabel
            let finalDraft = media?.draft ?? draftSnapshot
            let result = await Self.persistAndAuditDraft(
                finalDraft, databaseManager: db,
                allowClearGuessed: allowClearGuessed, manualErrorOverrides: manualErrorOverrides,
                wasUpdatingExisting: wasUpdating, mediaMs: media?.durationMs ?? 0,
                mediaCachedCount: media?.cachedCount ?? 0, mediaFailedCount: media?.failedCount ?? 0,
                mediaRejectedHostCount: media?.rejectedHostCount ?? 0,
                mediaWarningMessage: media?.diagnosticMessage, mediaOutcome: media,
                priorRichnessLookupError: priorRichnessLookupError,
                runContext: runContext, observabilityRecorder: observabilityRecorder
            )
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            let actionName = wasUpdating ? "capture_update" : "capture_confirm"
            switch result {
            case .success:
                spanEnded = true
                _ = traceSpan?.end(status: .ok)
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "capture", entityId: fp.dsNonEmpty ?? pageKind,
                    outcome: .committed, durationMs: elapsedMs, trace: traceSpan?.context
                )
                if let warning = media?.diagnosticMessage?.dsNonEmpty { onMediaWarning?(warning) }
                onSaved(finalDraft)
            case .failure(let error):
                spanEnded = true
                _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription])
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "capture", entityId: fp.dsNonEmpty ?? pageKind,
                    outcome: .rolledBack, durationMs: elapsedMs, errorCategory: .database,
                    errorMessage: error.localizedDescription, trace: traceSpan?.context
                )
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
        mediaWarningMessage: String? = nil, mediaOutcome: KoolearnMediaDownloader.MediaCacheOutcome? = nil,
        richnessLookupMs: Double? = nil, priorRichnessLookupError: String? = nil,
        runContext: CaptureRunContext? = nil, observabilityRecorder: ObservabilityRecorder? = nil
    ) async -> Result<Int64, Error> {
        await Task.detached(priority: .userInitiated) {
            let resolvedMediaMs = mediaOutcome?.durationMs ?? mediaMs
            let resolvedMediaCachedCount = mediaOutcome?.cachedCount ?? mediaCachedCount
            let resolvedMediaFailedCount = mediaOutcome?.failedCount ?? mediaFailedCount
            let resolvedMediaRejectedHostCount = mediaOutcome?.rejectedHostCount ?? mediaRejectedHostCount
            let resolvedMediaWarningMessage = mediaOutcome?.diagnosticMessage ?? mediaWarningMessage

            let meta = PracticeDraftHelpers.draftMetadata(of: finalDraft)
            let fp = PracticeDraftHelpers.resolvedFingerprint(draft: finalDraft, runContext: runContext)
            let sourceUrl = meta.url.dsNonEmpty ?? (runContext?.sourceUrl ?? "")
            let pageKind = KoolearnCaptureParser.canonicalPageKind(for: finalDraft, fallback: runContext?.pageKind ?? "unknown")

            var richnessBefore: Int?
            var persistedBefore: PersistedCaptureRichness?
            var richnessLookupError: String?
            var measuredRichnessLookupMs: Double?
            let isSnapshotDraft: Bool = if case .snapshot = finalDraft { true } else { false }
            if !isSnapshotDraft {
                let lookupStart = RuntimePerfSampler.monotonicUptimeNanoseconds()
                do {
                    persistedBefore = try db.fetchPersistedCaptureRichness(forFingerprint: fp, fallbackDraft: finalDraft)
                    if persistedBefore?.isArchivedMatch != true {
                        richnessBefore = persistedBefore?.detailScore
                    }
                } catch {
                    richnessLookupError = error.localizedDescription
                    logger.notice("Failed to fetch richness_before: \(error.localizedDescription, privacy: .public)")
                }
                measuredRichnessLookupMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- lookupStart) / 1_000_000.0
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
                var rawSaveFailureAnomalies: [CaptureQualityAnomaly] = []
                func saveRaw(_ label: String) -> Int64? {
                    if let prePersistedId = runContext?.prePersistedRawCaptureID { return prePersistedId }
                    guard let rawData = runContext?.rawPayloadData else { return nil }
                    let snap = RawSnapshotDraft(
                        sourceUrl: sourceUrl, pageTitle: meta.title, skillHint: pageKind,
                        payloadJson: KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: rawData), status: .failed
                    )
                    do { return try db.saveRawSnapshot(snap) }
                    catch {
                        let msg = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                        logger.notice("Diagnostic raw capture failed (\(label, privacy: .public)): \(msg, privacy: .public)")
                        recorder.recordErrorAndRecovery(
                            category: .database,
                            source: "capture_sheet",
                            code: "raw_snapshot_save_failed",
                            message: msg,
                            extra: [
                                "stage": label,
                                "page_kind": pageKind,
                                "source_url": ObsSanitizer.sanitizeURL(sourceUrl),
                            ]
                        )
                        rawSaveFailureAnomalies.append(.init(
                            code: "raw_snapshot_save_failed",
                            severity: "warning",
                            message: "Diagnostic raw snapshot save failed (\(label)): \(msg)",
                            details: ["stage": label]
                        ))
                        return nil
                    }
                }

                var baseMeta: [String: String] = [:]
                if let mediaOutcome {
                    for (k, v) in mediaOutcome.summaryMeta(maxFailures: 10) {
                        baseMeta[k] = v
                    }
                }
                if resolvedMediaCachedCount > 0 { baseMeta["cached_media_count"] = "\(resolvedMediaCachedCount)" }
                if resolvedMediaRejectedHostCount > 0 { baseMeta["rejected_host_count"] = "\(resolvedMediaRejectedHostCount)" }
                if let persistedBefore, persistedBefore.dedupMatchKind != .exactFingerprint {
                    baseMeta["dedup_match_kind"] = persistedBefore.dedupMatchKind.rawValue
                    if let matchedId = persistedBefore.matchedRecordId { baseMeta["matched_record_id"] = "\(matchedId)" }
                    if let matchedFp = persistedBefore.matchedFingerprint?.dsNonEmpty { baseMeta["matched_fingerprint"] = matchedFp }
                }
                let totalRichnessLookupMs: Double? = switch (richnessLookupMs, measuredRichnessLookupMs) {
                case let (a?, b?): max(0, a) + max(0, b)
                case let (a?, nil): max(0, a)
                case let (nil, b?): max(0, b)
                case (nil, nil): nil
                }
                if let totalRichnessLookupMs, totalRichnessLookupMs.isFinite {
                    baseMeta["richness_lookup_ms"] = String(format: "%.2f", totalRichnessLookupMs)
                }

                func mergeAnomalies(_ auditResult: CaptureQualityAuditResult, _ extra: [CaptureQualityAnomaly]) -> String {
                    KoolearnCaptureParser.mergeAnomaliesJSON(
                        audit: auditResult, parseDiagnostics: runContext?.parseDiagnostics ?? [], extraAnomalies: extra
                    )
                }

                func auditDraft(snapshotStatus: RawCaptureStatus?) -> CaptureQualityAuditResult {
                    if case .snapshot(let snapshot) = finalDraft {
                        return CaptureQualityAuditor.auditSnapshot(
                            snapshot, richnessBefore: richnessBefore, persistedStatus: snapshotStatus
                        )
                    }
                    return CaptureQualityAuditor.audit(
                        draft: finalDraft, richnessBefore: richnessBefore,
                        failedMediaDownloads: resolvedMediaFailedCount,
                        attachmentStore: db.attachmentStore, checkLocalMediaCache: true
                    )
                }

                var sharedExtraAnomalies: [CaptureQualityAnomaly] = []
                if resolvedMediaRejectedHostCount > 0 {
                    sharedExtraAnomalies.append(.init(
                        code: "media_host_rejected", severity: "error",
                        message: "\(resolvedMediaRejectedHostCount) remote media URL(s) rejected by host allowlist.",
                        details: ["rejected_count": "\(resolvedMediaRejectedHostCount)"]
                    ))
                }
                let effectiveRichnessLookupError = richnessLookupError?.dsNonEmpty ?? priorRichnessLookupError?.dsNonEmpty
                if let effectiveRichnessLookupError {
                    let sanitizedLookupErr = ObsSanitizer.sanitizeText(effectiveRichnessLookupError, maxLength: 256)
                    sharedExtraAnomalies.append(.init(
                        code: "db_richness_lookup_failed", severity: "warning",
                        message: "Failed to read prior richness score before save: \(sanitizedLookupErr)"
                    ))
                    recorder.recordErrorAndRecovery(
                        category: .database,
                        source: "capture_sheet",
                        code: "db_richness_lookup_failed",
                        message: sanitizedLookupErr,
                        extra: [
                            "page_kind": pageKind,
                            "origin": richnessLookupError != nil ? "persist_and_audit" : "auto_capture_lookup",
                        ]
                    )
                }

                let audit: CaptureQualityAuditResult
                let anomaliesJSON: String
                let resolvedOutcome: ObsCaptureOutcome
                let resolvedErrorCode: String?
                let resolvedErrorDetail: String?
                let resolvedRawId: Int64?
                let resolvedSavedLogID: Int64?
                let resolvedTargetTable: String?

                switch saveResult {
                case .failure(let err):
                    let rawId = saveRaw("save error")
                    audit = auditDraft(snapshotStatus: rawId != nil ? .failed : nil)
                    let failureExtra: [CaptureQualityAnomaly] = [.init(
                        code: "db_save_failed", severity: "error", message: "Database save failed: \(err.localizedDescription)"
                    )] + sharedExtraAnomalies + rawSaveFailureAnomalies
                    anomaliesJSON = mergeAnomalies(audit, failureExtra)
                    (resolvedOutcome, resolvedErrorCode, resolvedErrorDetail, resolvedRawId, resolvedSavedLogID, resolvedTargetTable) = (
                        .incomplete, "db_save_failed", err.localizedDescription, rawId, nil, nil
                    )

                case .success(let savedLogId):
                    let snapStatus: RawCaptureStatus? = if case .snapshot(let s) = finalDraft { s.status } else { nil }
                    audit = auditDraft(snapshotStatus: snapStatus)
                    let initialAnomaliesJSON = mergeAnomalies(audit, sharedExtraAnomalies)
                    let (outcome, code, detail): (ObsCaptureOutcome, String?, String?) =
                        if resolvedMediaFailedCount > 0 || resolvedMediaRejectedHostCount > 0 {
                            (
                                .mediaFailed,
                                resolvedMediaFailedCount > 0 ? "media_download_failed" : "media_host_rejected",
                                resolvedMediaWarningMessage ?? sharedExtraAnomalies.first?.message
                            )
                        } else if case .snapshot = finalDraft {
                            (
                                PracticeDraftHelpers.isTerminalParseFailure(runContext) ? .parseError : .incomplete,
                                runContext?.parseErrorCode ?? "snapshot_fallback",
                                runContext?.parseErrorDetail
                            )
                        } else {
                            (((persistedBefore != nil && persistedBefore?.isArchivedMatch != true) || wasUpdatingExisting) ? .upgraded : .saved, nil, nil)
                        }
                    let rawId: Int64? = if isSnapshotDraft { savedLogId }
                        else if outcome.isFailure || initialAnomaliesJSON != "[]" || audit.hasRegression { saveRaw("anomalous save") }
                        else { nil }
                    anomaliesJSON = rawSaveFailureAnomalies.isEmpty
                        ? initialAnomaliesJSON
                        : mergeAnomalies(audit, sharedExtraAnomalies + rawSaveFailureAnomalies)
                    let effectiveSavedLogID: Int64? = isSnapshotDraft ? nil : savedLogId
                    (resolvedOutcome, resolvedErrorCode, resolvedErrorDetail, resolvedRawId, resolvedSavedLogID, resolvedTargetTable) = (
                        outcome, code, detail, rawId, effectiveSavedLogID, PracticeDraftHelpers.targetTable(for: finalDraft)
                    )
                }

                recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
                    draft: finalDraft, fingerprint: fp, runContext: runContext, outcome: resolvedOutcome,
                    sourceUrlOverride: sourceUrl, pageKindOverride: pageKind, mediaMs: resolvedMediaMs, dbMs: dbMs,
                    errorCode: resolvedErrorCode, errorDetail: resolvedErrorDetail, rawCaptureId: resolvedRawId,
                    qualityJSON: audit.qualityJSON, anomaliesJSON: anomaliesJSON,
                    richnessBefore: richnessBefore, richnessAfter: audit.richnessScore,
                    metaExtra: baseMeta.isEmpty ? nil : baseMeta,
                    savedLogID: resolvedSavedLogID, targetTable: resolvedTargetTable
                ))
            }
            return saveResult
        }.value
    }

    nonisolated private static func isRemoteURLString(_ raw: String) -> Bool {
        let lower = raw.dsTrimmed.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//")
    }

    nonisolated private static func zipMediaRefs(kind: MediaRefKind, remotes: [String], locals: [String]) -> [MediaRef] {
        remotes.compactMap(\.dsNonEmpty).enumerated().map { idx, remote in
            (kind, idx < locals.count ? locals[idx] : "", remote)
        }
    }

    nonisolated private static func resolvedCachedMediaURL(
        localPath: String, remoteURL: String, sourceUrl: String, attachmentStore: AttachmentStore
    ) -> URL? {
        if let local = localPath.dsNonEmpty, !isRemoteURLString(local) {
            if let url = attachmentStore.existingFileURL(forRelativePath: local) { return url }
            if FileManager.default.fileExists(atPath: local) { return URL(fileURLWithPath: local) }
        }
        guard let remote = remoteURL.dsNonEmpty else { return nil }
        let normalized = KoolearnMediaDownloader.normalizedDownloadURL(from: remote, sourceUrl: sourceUrl)?.absoluteString ?? remote
        guard let rel = attachmentStore.cachedRelativePath(forRemoteURL: normalized)
            ?? (normalized != remote ? attachmentStore.cachedRelativePath(forRemoteURL: remote) : nil)
        else { return nil }
        return attachmentStore.existingFileURL(forRelativePath: rel)
    }

    nonisolated private static func writingImageRefs(for writing: CapturedWritingDraft) -> [MediaRef] {
        var refs: [MediaRef] = []
        let pLocal = writing.imagePath.dsTrimmed
        let pRemote = writing.imageUrl.dsTrimmed
        if !pLocal.isEmpty || !pRemote.isEmpty {
            refs.append((.chart, pLocal, !pRemote.isEmpty ? pRemote : (isRemoteURLString(pLocal) ? pLocal : "")))
        }
        let extraLocals = writing.extraImagePaths.map(\.dsTrimmed)
        refs.append(contentsOf: zipMediaRefs(kind: .chart, remotes: writing.extraImageUrls, locals: extraLocals))
        for local in extraLocals where !local.isEmpty {
            if isRemoteURLString(local) { refs.append((.chart, local, local)) }
            else if !refs.contains(where: { $0.localPath == local }) { refs.append((.chart, local, "")) }
        }
        return refs
    }

    nonisolated private static func loadWritingChartBitmaps(
        for writing: CapturedWritingDraft, attachmentStore: AttachmentStore
    ) -> [DecodedAttachmentBitmap] {
        var seen = Set<String>()
        return writingImageRefs(for: writing).compactMap { ref in
            guard let url = resolvedCachedMediaURL(
                localPath: ref.localPath, remoteURL: ref.remoteURL,
                sourceUrl: writing.sourceUrl, attachmentStore: attachmentStore
            ), seen.insert(url.standardizedFileURL.path).inserted else { return nil }
            return AttachmentStore.decodeBitmap(atPath: url.path, maxPixelSize: 1200)
        }
    }

    nonisolated private static func draftMediaRefs(for draft: CaptureDraft) -> [MediaRef] {
        switch draft {
        case .objectiveTest(let objective):
            return objective.materials.flatMap { m -> [MediaRef] in
                var list: [MediaRef] = []
                if objective.skill == .listening, let audio = m.audioUrl.dsNonEmpty { list.append((.audio, m.audioLocalPath, audio)) }
                for g in m.questionGroups {
                    list.append(contentsOf: zipMediaRefs(kind: .image, remotes: g.imageUrls ?? [], locals: g.imageLocalPaths ?? []))
                }
                return list
            }
        case .writing(let writing): return writingImageRefs(for: writing).filter { !$0.remoteURL.isEmpty }
        case .speaking(let speaking):
            return speaking.questions.flatMap { q in
                [(q.questionAudioLocalPath, q.questionAudioUrl), (q.userAudioLocalPath, q.userAudioUrl)].compactMap { local, remote in
                    remote.dsNonEmpty.map { (.audio, local, $0) }
                }
            }
        case .snapshot: return []
        }
    }

    nonisolated private static func needsMediaBinding(for draft: CaptureDraft) -> Bool {
        draftMediaRefs(for: draft).contains { $0.localPath.dsNonEmpty == nil || isRemoteURLString($0.localPath) }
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
        return item.autoErrorType.dsNonEmpty ?? ListeningErrorType.needsReview.rawValue
    }

    private var errorDisplayLabel: String {
        normalizedErrorCode.isEmpty ? "" : ErrorTypeMenuBuilder.shortLabel(skill: skill, code: normalizedErrorCode)
    }

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.s3) {
            Text("Q\(item.qNum)").font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.ink)
                .frame(width: 48, height: DS.Font.lh20, alignment: .leading)
            answerComparison.frame(maxWidth: .infinity, alignment: .leading)
            errorTypeCell.frame(width: 160, height: DS.Font.lh20, alignment: .leading)
            guessedCell.frame(width: DS.Space.compactHitSize, height: DS.Font.lh20, alignment: .center)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: item.isGuessed)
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
                userAnswer: item.userAnswer, correctAnswer: ObjectiveMaterialNormalizer.normalizeAnswerDisplay(item.correctAnswer), state: state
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
            .obsControlId("capture_toggle_guessed")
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
    var onEditFinished: ((_ before: String, _ after: String, _ cancelled: Bool, _ trigger: String) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var textBeforeEdit = ""
    @State private var didResolveCurrentEdit = true

    private func finishEdit(cancelled: Bool, trigger: String) {
        guard !didResolveCurrentEdit else { return }
        didResolveCurrentEdit = true
        let before = textBeforeEdit
        let attempted = text
        if cancelled { text = before }
        isEditing = false
        onEditFinished?(before, attempted, cancelled, trigger)
    }

    var body: some View {
        let isEmpty = text.dsTrimmed.isEmpty
        let displayText = isEmpty ? placeholder : text
        Group {
            if isEditing {
                DSInputField(text: $text, placeholder: placeholder, size: .regular, showsFocusRing: true, onSubmit: {
                    finishEdit(cancelled: false, trigger: "return_key")
                })
                .focused(isFocused)
                .frame(minWidth: 160, maxWidth: 360, alignment: .leading)
                .onKeyPress(.escape) {
                    finishEdit(cancelled: true, trigger: "escape")
                    return .handled
                }
                .onChange(of: isFocused.wrappedValue) { _, focused in
                    if !focused && isEditing { finishEdit(cancelled: false, trigger: "blur") }
                }
            } else {
                DSPressableButton {
                    textBeforeEdit = text
                    didResolveCurrentEdit = false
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
                .obsControlId("capture_title_edit")
                .dsTrackHover($isHovered)
                .help("点击修改名称：\(displayText)")
                .accessibilityLabel("修改名称：\(displayText)")
            }
        }
        .onChange(of: isEditing) { _, editing in
            if !editing && !didResolveCurrentEdit {
                finishEdit(cancelled: false, trigger: "save_button")
            }
        }
    }
}
