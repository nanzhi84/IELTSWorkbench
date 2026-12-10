import AppKit
import IELTSData
import ImageIO
import SwiftUI

// MARK: - Shared Review Utilities

extension String {
    var trimmedReviewText: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    var nonEmptyReview: String? {
        let trimmed = trimmedReviewText
        return trimmed.isEmpty ? nil : trimmed
    }

    var collapsedReviewWhitespace: String {
        replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    func truncatedReviewText(maxChars: Int) -> String {
        guard count > maxChars else { return self }
        return String(self[..<index(startIndex, offsetBy: max(1, maxChars - 1))]).trimmedReviewText + "…"
    }
}

func reviewWithoutAnimation(_ updates: () -> Void) {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx, updates)
}

extension Array {
    /// First index where `belongsInSecondPartition` is `true` in a partitioned array (binary search).
    func partitionPoint(where belongsInSecondPartition: (Element) -> Bool) -> Int {
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if belongsInSecondPartition(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}

final class ReviewBoundedCache<Key: Hashable, Value>: @unchecked Sendable {
    private final class KeyBox: NSObject {
        let key: Key
        private let cachedHash: Int
        init(_ key: Key) { (self.key, cachedHash) = (key, key.hashValue) }
        override var hash: Int { cachedHash }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox).map { cachedHash == $0.cachedHash && key == $0.key } ?? false }
    }

    private final class ValueBox: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let cache = NSCache<KeyBox, ValueBox>()

    init(countLimit: Int, registerPurge: Bool = true) {
        cache.countLimit = max(1, countLimit)
        if registerPurge { ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.cache.removeAllObjects() } }
    }

    func clear() { cache.removeAllObjects() }
    func value(forKey key: Key) -> Value? { cache.object(forKey: KeyBox(key))?.value }
    func set(_ value: Value, forKey key: Key) { cache.setObject(ValueBox(value), forKey: KeyBox(key)) }

    func getOrInsert(_ key: Key, build: () -> Value) -> Value {
        let boxed = KeyBox(key)
        if let existing = cache.object(forKey: boxed) { return existing.value }
        let built = build()
        cache.setObject(ValueBox(built), forKey: boxed)
        return built
    }
}

final class ReviewLockedLazy<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Value?

    func get(_ build: () -> Value) -> Value {
        if let hit = lock.withLock({ cached }) { return hit }
        let built = build()
        return lock.withLock {
            if let hit = cached { return hit }
            cached = built
            return built
        }
    }
}

@MainActor
final class ReviewUnobservedBox<Value>: ObservableObject {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
final class ReviewTaskGate: ObservableObject {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    var pendingReloadFlag: Bool?
    var isRunning: Bool { task != nil }
    deinit { task?.cancel() }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func handleActiveChange(isActive: Bool, onDeactivate: () -> Void, onFlushPending: (Bool) -> Void) {
        if isActive {
            guard let flag = pendingReloadFlag else { return }
            pendingReloadFlag = nil
            onFlushPending(flag)
            return
        }
        if isRunning {
            cancel()
            pendingReloadFlag = pendingReloadFlag ?? false
        }
        onDeactivate()
    }

    func deferIfInactive(_ isActive: Bool, flag: Bool) -> Bool {
        guard !isActive else { return false }
        pendingReloadFlag = (pendingReloadFlag ?? false) || flag
        return true
    }

    func deferOrRun(isActive: Bool, hasRecord: Bool, flag: Bool, onClearEmpty: () -> Void, onRun: (Bool) -> Void) {
        if isActive {
            pendingReloadFlag = nil
            onRun(flag)
        } else if !hasRecord {
            onClearEmpty()
            pendingReloadFlag = nil
        } else {
            pendingReloadFlag = (pendingReloadFlag ?? false) || flag
        }
    }

    func run<Value: Sendable>(
        work: @escaping @Sendable () async throws -> Value,
        onComplete: @escaping @MainActor (Result<Value, Error>) -> Void
    ) {
        cancel()
        generation &+= 1
        let expected = generation
        task = Task { [weak self] in
            let result: Result<Value, Error> = await Task.detached(priority: .userInitiated) {
                do { return .success(try await work()) } catch { return .failure(error) }
            }.value
            guard let self, !Task.isCancelled, self.generation == expected else { return }
            self.task = nil
            onComplete(result)
        }
    }
}

enum ReviewClipEquality {
    static func equal(_ lhs: ClippableTextContext?, _ rhs: ClippableTextContext?) -> Bool {
        lhs.flatMap { l in rhs.map { l.isStructurallyEqual(to: $0) } } ?? (lhs == nil && rhs == nil)
    }
}

struct ReviewClipState {
    var texts: [String] = []
    var version: UInt64 = 0
    private var optimisticKeys: Set<String> = []

    mutating func reset(clearTexts: Bool = false) {
        optimisticKeys.removeAll()
        if clearTexts { texts = [] }
    }

    mutating func replace(with loaded: [String], bumpVersion: Bool = false) {
        optimisticKeys.removeAll()
        texts = loaded
        if bumpVersion { version &+= 1 }
    }

    private func contains(_ candidate: String) -> Bool { texts.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame } }

    mutating func applyOptimistic(_ selectedText: String) {
        guard let trimmed = selectedText.nonEmptyReview, !contains(trimmed) else { return }
        texts.append(trimmed)
        optimisticKeys.insert(trimmed.lowercased())
        version &+= 1
    }

    mutating func rollback(_ selectedText: String) {
        guard let key = selectedText.nonEmptyReview?.lowercased(), optimisticKeys.remove(key) != nil else { return }
        let prev = texts.count
        texts.removeAll { $0.trimmedReviewText.lowercased() == key }
        if texts.count != prev { version &+= 1 }
    }

    mutating func confirm(_ selectedText: String?) {
        guard let trimmed = selectedText?.nonEmptyReview else { return }
        optimisticKeys.remove(trimmed.lowercased())
        guard !contains(trimmed) else { return }
        texts.append(trimmed)
        version &+= 1
    }
}

struct ReviewClipSaveContext {
    let databaseManager: DatabaseManager
    let onSaved: (String?) -> Void
    let onError: (String) -> Void
    let onOptimisticSave: (String) -> Void
    let onSaveRollback: (String) -> Void

    @MainActor
    static func standard(
        databaseManager: DatabaseManager,
        clipState: Binding<ReviewClipState>,
        onClipSaved: (() -> Void)? = nil,
        onDataChanged: (() -> Void)? = nil,
        onShowNotice: ((String, Bool) -> Void)? = nil
    ) -> Self {
        Self(
            databaseManager: databaseManager,
            onSaved: {
                clipState.wrappedValue.confirm($0)
                if let onClipSaved { onClipSaved() } else { onDataChanged?() }
            },
            onError: { onShowNotice?("保存词句失败：\($0)", true) },
            onOptimisticSave: { clipState.wrappedValue.applyOptimistic($0) },
            onSaveRollback: { clipState.wrappedValue.rollback($0) }
        )
    }
}

@MainActor
final class ReviewMultiPaneClipCoordinator<Pane: Hashable>: ObservableObject {
    @MainActor
    struct Slot {
        let anchorRef = ReviewOverlayAnchorRef()
        let clipBox: SelectionClipHostBox
        let lookupBox = DictionaryLookupHostBox()
        var clipController: SelectionClipHostController { clipBox.controller }
        var lookupStore: DictionaryLookupStore { lookupBox.store }
    }

    let selectionCoordinator = ReviewTextSelectionCoordinator()
    private let slots: [Pane: Slot]
    private let orderedSlots: [Slot]

    init(paneBoxes: [(Pane, SelectionClipHostBox)]) {
        let built = paneBoxes.map { ($0.0, Slot(clipBox: $0.1)) }
        slots = Dictionary(uniqueKeysWithValues: built)
        orderedSlots = built.map(\.1)
    }

    func slot(for pane: Pane) -> Slot { slots[pane] ?? orderedSlots[0] }
    func anchorRef(for pane: Pane) -> ReviewOverlayAnchorRef { slot(for: pane).anchorRef }
    func clipController(for pane: Pane) -> SelectionClipHostController { slot(for: pane).clipController }
    func lookupStore(for pane: Pane) -> DictionaryLookupStore { slot(for: pane).lookupStore }
    var hasActiveDraft: Bool { orderedSlots.contains { $0.clipController.activeDraft != nil } }
    var hasPinnedDraft: Bool {
        orderedSlots.contains { $0.clipController.activeDraft != nil && $0.clipController.presentationMode == .pinned }
    }

    func dismissOthers(except pane: Pane) {
        let keep = clipController(for: pane)
        orderedSlots.forEach { if $0.clipController !== keep { $0.clipController.dismiss() } }
    }
    func dismissAllClips() { orderedSlots.forEach { $0.clipController.dismiss() } }
    func clearAllLookups() { orderedSlots.forEach { $0.lookupStore.clear() } }

    func dismissAll() {
        dismissAllClips()
        clearAllLookups()
        LocalDictionaryPopoverPresenter.shared.dismiss()
        selectionCoordinator.clearSelection()
    }

    func present(in pane: Pane, draft: SelectionClipDraft) {
        dismissOthers(except: pane)
        clipController(for: pane).present(draft)
    }

    func presentDirectPhrase(
        in pane: Pane, phrase: String, contextSentence: String, noteHint: String,
        skill: Skill, sourceTest: String, sourceURL: String = "", anchorRect: CGRect
    ) {
        guard let cleanPhrase = phrase.nonEmptyReview else { return }
        selectionCoordinator.clearSelection()
        let finalCtx = contextSentence.nonEmptyReview ?? cleanPhrase
        let r = StudyClip.resolveHighlightRange(selectedText: cleanPhrase, contextSentence: finalCtx, start: 0, end: cleanPhrase.count)
        present(
            in: pane,
            draft: SelectionClipDraft(
                selectedText: cleanPhrase, contextSentence: finalCtx, highlightStart: r.start, highlightEnd: r.end,
                note: "", meaning: noteHint.trimmedReviewText, skill: skill, sourceTest: sourceTest.trimmedReviewText,
                sourceURL: sourceURL, anchorX: Double(anchorRect.minX), anchorY: Double(anchorRect.minY),
                anchorWidth: Double(anchorRect.width), anchorHeight: Double(anchorRect.height),
                overlapsHighlight: false, pageHighlightCount: 0
            )
        )
    }

    func saveDraft(_ draft: SelectionClipDraft, in pane: Pane, save: ReviewClipSaveContext, clearSelection: (() -> Void)? = nil) {
        dismissOthers(except: pane)
        if clipController(for: pane).save(
            draft, databaseManager: save.databaseManager, onSaved: { save.onSaved(draft.selectedText) },
            onError: save.onError, onOptimisticSave: save.onOptimisticSave, onSaveRollback: save.onSaveRollback
        ) {
            if let clearSelection { clearSelection() } else { selectionCoordinator.clearSelection() }
        }
    }

    func quickSaveSelection(
        in pane: Pane, payload: ReviewClipSelectionPayload, skill: Skill, sourceTest: String,
        sourceURL: String = "", save: ReviewClipSaveContext, clearSelection: (() -> Void)? = nil
    ) {
        saveDraft(
            payload.toSelectionClipDraft(skill: skill, sourceTest: sourceTest.trimmedReviewText, sourceURL: sourceURL),
            in: pane, save: save, clearSelection: clearSelection
        )
    }
}

struct ReviewClipPaneHost<Pane: Hashable, Content: View>: View {
    let coordinator: ReviewMultiPaneClipCoordinator<Pane>
    let pane: Pane
    let clipTargetContext: ReviewClipTargetContext
    let save: ReviewClipSaveContext
    var isSuppressed = false
    var onLookUp: ((SelectionClipDraft) -> Bool)? = nil
    var onClearSelection: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        let host = coordinator.clipController(for: pane)
        ClipHostContainer(
            anchorRef: coordinator.anchorRef(for: pane), host: host, databaseManager: save.databaseManager,
            lookupStore: coordinator.lookupStore(for: pane), isSuppressed: isSuppressed,
            selectionCoordinator: coordinator.selectionCoordinator, clipTargetContext: clipTargetContext,
            onLookUp: onLookUp, onClearSelection: onClearSelection,
            onClipSaved: { save.onSaved(host.lastSavedSelectedText) },
            onError: save.onError, onOptimisticSave: save.onOptimisticSave, onSaveRollback: save.onSaveRollback,
            content: content
        )
    }
}

extension ReviewClipPaneHost {
    init(
        coordinator: ReviewMultiPaneClipCoordinator<Pane>, pane: Pane,
        clipTargetContext: ReviewClipTargetContext, clippedTexts: [String],
        save: ReviewClipSaveContext, contextSave: ReviewClipSaveContext? = nil,
        beforePresent: (() -> Void)? = nil, onLookUp: ((SelectionClipDraft) -> Bool)? = nil,
        onClearSelection: (() -> Void)? = nil, onContextClearSelection: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) {
        let activeSave = contextSave ?? save
        let ctx = ClippableTextContext(
            clippedTexts: clippedTexts, overlayAnchorRef: coordinator.anchorRef(for: pane),
            selectionCoordinator: coordinator.selectionCoordinator,
            onClipSelection: { [weak coordinator] payload in
                beforePresent?()
                coordinator?.present(in: pane, draft: payload.toSelectionClipDraft(
                    skill: clipTargetContext.skill, sourceTest: clipTargetContext.sourceTest.trimmedReviewText,
                    sourceURL: clipTargetContext.sourceURL
                ))
            },
            onQuickClip: { [weak coordinator] payload in
                beforePresent?()
                coordinator?.quickSaveSelection(
                    in: pane, payload: payload, skill: clipTargetContext.skill,
                    sourceTest: clipTargetContext.sourceTest, sourceURL: clipTargetContext.sourceURL, save: activeSave
                )
            },
            onClearSelection: onContextClearSelection ?? { coordinator.dismissAllClips() },
            onLookUp: { [weak coordinator] term, point in
                if let cleaned = term.nonEmptyReview { coordinator?.lookupStore(for: pane).trigger(term: cleaned, at: point) }
            }
        )
        self.init(
            coordinator: coordinator, pane: pane, clipTargetContext: clipTargetContext, save: save,
            onLookUp: onLookUp, onClearSelection: onClearSelection
        ) { content(ctx) }
    }
}

struct ReviewClipSelectableText: View {
    enum Source {
        case reading(String)
        case lazyAttributed(AnyHashable, () -> NSAttributedString)
    }

    let source: Source
    var clippableTargets: [ReviewClippableTarget] = []
    var wholeUnitMenuTitle = "整段"
    var sentenceMenuTitle = "所在原句"
    let clip: ClippableTextContext

    var body: some View {
        switch source {
        case .reading(let text):
            ReviewSelectableTextView(
                plainText: text, font: DS.Font.nsReading, color: DS.Color.nsInk, lineSpacing: DS.Font.lineSpacingReading,
                clippableTargets: clippableTargets, clippedTexts: clip.clippedTexts,
                wholeUnitMenuTitle: wholeUnitMenuTitle, sentenceMenuTitle: sentenceMenuTitle,
                overlayAnchorRef: clip.overlayAnchorRef, selectionCoordinator: clip.selectionCoordinator,
                onClipSelection: clip.onClipSelection, onQuickClip: clip.onQuickClip,
                onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        case .lazyAttributed(let contentKey, let builder):
            ReviewSelectableTextView(
                contentKey: contentKey, attributedTextBuilder: builder, clippedTexts: clip.clippedTexts,
                wholeUnitMenuTitle: wholeUnitMenuTitle, sentenceMenuTitle: sentenceMenuTitle,
                overlayAnchorRef: clip.overlayAnchorRef, selectionCoordinator: clip.selectionCoordinator,
                onClipSelection: clip.onClipSelection, onQuickClip: clip.onQuickClip,
                onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum ReviewTextSpanSearch {
    static func isASCIIAlnum(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber) }

    static func enclosingSentence(for range: Range<String.Index>, in text: String, fallback: String? = nil) -> String {
        let extracted = ReviewSentenceExtractor.extract(selectedRange: NSRange(range, in: text), in: text).contextSentence
        return extracted.isEmpty ? (fallback ?? text.trimmedReviewText) : extracted
    }

    static func findNonOverlappingRange(
        of needle: String, in haystack: String, usedRanges: [Range<String.Index>]
    ) -> Range<String.Index>? {
        guard !needle.isEmpty, !haystack.isEmpty else { return nil }
        for options in [[], [.caseInsensitive, .diacriticInsensitive]] as [String.CompareOptions] {
            var start = haystack.startIndex
            while start < haystack.endIndex, let found = haystack.range(of: needle, options: options, range: start..<haystack.endIndex) {
                if !usedRanges.contains(where: { $0.overlaps(found) }) { return found }
                start = found.upperBound
            }
        }
        return nil
    }

    static func findWordBoundedRange(
        of needle: String, in haystack: String,
        options: String.CompareOptions = [.caseInsensitive], allowUnderscore: Bool = false
    ) -> Range<String.Index>? {
        guard !needle.isEmpty, !haystack.isEmpty else { return nil }
        let isWord: (Character) -> Bool = { isASCIIAlnum($0) || (allowUnderscore && $0 == "_") }
        let checkL = needle.first.map(isWord) ?? false
        let checkR = needle.last.map(isWord) ?? false
        var start = haystack.startIndex
        while start < haystack.endIndex,
              let range = haystack.range(of: needle, options: options, range: start..<haystack.endIndex) {
            let prevOk = !checkL || range.lowerBound == haystack.startIndex
                || !isWord(haystack[haystack.index(before: range.lowerBound)])
            let nextOk = !checkR || range.upperBound == haystack.endIndex || !isWord(haystack[range.upperBound])
            if prevOk && nextOk { return range }
            start = range.upperBound
        }
        return nil
    }

    static func buildClippableTargets(
        in text: String, items: [(phrase: String, fallbackContext: String, hint: String)]
    ) -> [ReviewClippableTarget] {
        var targets: [ReviewClippableTarget] = []
        var seen = Set<String>()
        var occupied: [Range<String.Index>] = []
        for item in items {
            guard let phrase = item.phrase.nonEmptyReview, seen.insert(phrase.lowercased()).inserted else { continue }
            let enclosing = findNonOverlappingRange(of: phrase, in: text, usedRanges: occupied).map { found in
                occupied.append(found)
                return enclosingSentence(for: found, in: text, fallback: text.trimmedReviewText)
            } ?? item.fallbackContext.nonEmptyReview ?? text
            targets.append(.init(phrase: phrase, context: enclosing, meaningHint: item.hint))
        }
        return targets
    }
}

extension View {
    func reviewLeadingFill() -> some View { frame(minWidth: 0, maxWidth: .infinity, alignment: .leading) }

    func reviewProseHeaderFrame() -> some View {
        padding(.top, DS.Space.splitInset)
            .padding(.horizontal, DS.Space.splitInset)
            .frame(maxWidth: DS.Layout.proseMaxWidth + DS.Space.splitInset * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    func reviewPaneHover(isSurfaceActive: Bool, isHovered: Binding<Bool>) -> some View {
        onHover { hovering in
            let next = isSurfaceActive && hovering
            if isHovered.wrappedValue != next { isHovered.wrappedValue = next }
        }
        .onChange(of: isSurfaceActive) { _, active in if !active && isHovered.wrappedValue { isHovered.wrappedValue = false } }
        .onDisappear { if isHovered.wrappedValue { isHovered.wrappedValue = false } }
    }
}

struct SubjectivePaneVersion: Hashable {
    let recordId: Int64
    let epoch: UInt64
    let sourceTest, sourceUrl: String
    let clippedMatcherId: ObjectIdentifier
    let isActive: Bool
    var tag = 0, isLoading = false, statusRaw = ""
    var selectedItemId: Int64?
    var scrollToken: UUID?
}

extension ReviewSentenceExpansionStore {
    func handleNavigationKey(
        _ keyCode: UInt16, scope: AnyHashable, expandableIndices: [Int], defaultIndex: Int?, beforeStep: () -> Void
    ) -> Bool {
        if keyCode == 53 { return collapseAll(in: scope, defaultIndex: defaultIndex) }
        guard (keyCode == 125 || keyCode == 126), !expandableIndices.isEmpty else { return false }
        beforeStep()
        step(delta: keyCode == 125 ? 1 : -1, expandableIndices: expandableIndices, in: scope, defaultIndex: defaultIndex)
        return true
    }
}

struct ReviewProseScrollPane<Content: View>: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    var topPadding: CGFloat = DS.Space.splitInset
    var bottomPadding: CGFloat = DS.Space.splitInset
    let onScrollActivity: () -> Void
    let onClearSelection: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                ReviewScrollActivitySentinel(
                    coordinateSpaceName: coordinateSpaceName, coordinator: coordinator, onScrollActivity: onScrollActivity
                )
                content()
                    .padding(.top, topPadding).padding(.bottom, bottomPadding).padding(.horizontal, DS.Space.splitInset)
                    .frame(maxWidth: DS.Layout.proseMaxWidth + DS.Space.splitInset * 2, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClearSelection) }
        }
        .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClearSelection) }
        .coordinateSpace(name: coordinateSpaceName)
    }
}

struct ReviewSentenceScrollPane<ScrollID: Hashable, Content: View>: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    let expansionStore: ReviewSentenceExpansionStore
    let scope: AnyHashable
    let clipContext: ClippableTextContext
    @Binding var scrollViewportHeight: CGFloat
    @Binding var hasUserScrolled: Bool
    var topScrollToken: UUID?
    var topScrollAnchorId: String?
    let onScrollDismissOverlay: () -> Void
    let scrollTargetId: (Int) -> ScrollID
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewportHeightBox = ReviewUnobservedBox<CGFloat>(0)

    var body: some View {
        ScrollViewReader { scrollProxy in
            ReviewProseScrollPane(
                coordinateSpaceName: coordinateSpaceName, coordinator: coordinator,
                onScrollActivity: {
                    onScrollDismissOverlay()
                    if !hasUserScrolled {
                        if viewportHeightBox.value > 0 { scrollViewportHeight = viewportHeightBox.value }
                        hasUserScrolled = true
                    }
                },
                onClearSelection: {
                    clipContext.selectionCoordinator.clearSelection()
                    clipContext.onClearSelection()
                },
                content: content
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height.isFinite, height > 0 else { return }
                viewportHeightBox.value = height
                if hasUserScrolled, abs(scrollViewportHeight - height) >= 0.5 { scrollViewportHeight = height }
            }
            .onChange(of: topScrollToken) { _, _ in
                if let anchor = topScrollAnchorId { reviewWithoutAnimation { scrollProxy.scrollTo(anchor, anchor: .top) } }
            }
            .onChange(of: expansionStore.scrollRequest) { _, request in
                guard let request, request.scope == scope else { return }
                let targetId = scrollTargetId(request.index)
                if let anim = SentenceExpansionMotion.scrollAnimation(reduceMotion: reduceMotion) {
                    withAnimation(anim) { scrollProxy.scrollTo(targetId, anchor: .center) }
                } else {
                    scrollProxy.scrollTo(targetId, anchor: .center)
                }
            }
        }
    }
}

// MARK: - Question Mutation & Image Path Resolution

enum ReviewQuestionMutationHelper {
    private static func replacing(
        _ item: QuestionItem, isGuessed: Bool? = nil, autoErrorType: String? = nil, agyErrorType: String? = nil
    ) -> QuestionItem {
        QuestionItem(
            id: item.id, logId: item.logId, qNum: item.qNum, part: item.part,
            questionType: item.questionType, questionText: item.questionText,
            userAnswer: item.userAnswer, correctAnswer: item.correctAnswer,
            isCorrect: item.isCorrect, isGuessed: isGuessed ?? item.isGuessed,
            transcriptExcerpt: item.transcriptExcerpt, autoErrorType: autoErrorType ?? item.autoErrorType,
            agyErrorType: agyErrorType ?? item.agyErrorType, agyDiagnosis: item.agyDiagnosis,
            createdAt: item.createdAt, groupIndex: item.groupIndex, optionsJson: item.optionsJson,
            officialExplanation: item.officialExplanation, evidenceAnchorJson: item.evidenceAnchorJson
        )
    }

    static func applyingGuessedToggle(_ isGuessed: Bool, to item: QuestionItem) -> QuestionItem {
        let lucky = ListeningErrorType.guessedLucky.rawValue
        if isGuessed {
            return item.isCorrect ? replacing(item, isGuessed: true, autoErrorType: item.autoErrorType.nonEmptyReview ?? lucky) : item
        }
        return replacing(
            item, isGuessed: false,
            autoErrorType: (item.isCorrect && item.autoErrorType == lucky) ? "" : item.autoErrorType,
            agyErrorType: (item.isCorrect && item.agyErrorType == lucky) ? "" : item.agyErrorType
        )
    }

    static func applyingErrorType(_ errorType: String?, to item: QuestionItem) -> QuestionItem {
        replacing(item, agyErrorType: errorType?.trimmedReviewText ?? "")
    }

    static func resolveGroupImagePaths(for groups: [QuestionGroup], attachmentStore: AttachmentStore) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        func resolve(_ relPath: String?) -> String? {
            relPath?.nonEmptyReview.flatMap(attachmentStore.existingFileURL(forRelativePath:))?.standardizedFileURL.path
        }
        for group in groups {
            var resolved = ObjectiveReviewNavigation.collectUniqueTexts([(group.imageLocalPaths ?? []).compactMap(resolve)])
            let remotes = ObjectiveReviewNavigation.collectUniqueTexts([(group.imageUrls ?? []).compactMap(\.nonEmptyReview)])
            if resolved.count < remotes.count {
                resolved = ObjectiveReviewNavigation.collectUniqueTexts([
                    resolved, remotes.compactMap { resolve(attachmentStore.cachedRelativePath(forRemoteURL: $0)) },
                ])
            }
            if !resolved.isEmpty { result[group.groupIndex] = resolved }
        }
        return result
    }
}

// MARK: - Formatting Helpers

enum ReviewFormatting {
    static func band(_ value: Double?) -> String {
        value.flatMap { $0.isFinite ? DashboardChartStyle.formatOneDecimal($0) : nil } ?? "—"
    }

    struct TFNGRubricParts: Equatable {
        struct LegendRow: Equatable { let label, description: String }
        let intro: String
        let legend: [LegendRow]
    }

    private static let trailingBlankUnderscoreRegex = try? NSRegularExpression(pattern: #"\s*_{2,}\s*$"#)
    private static let listOfHeadingsPoolRegex = try? NSRegularExpression(
        pattern: #"\bList\s+of\s+Headings\s+i\b"#, options: [.caseInsensitive]
    )
    private static let leadingQuestionsPrefixRegex = try? NSRegularExpression(
        pattern: #"^Questions?\s+\d+(?:\s*(?:[-–—]|\band\b)\s*\d+)?\s*[\.:]?\s*"#, options: [.caseInsensitive]
    )
    private static let rubricSentenceGapRegex = try? NSRegularExpression(pattern: #"(?<=[.?!])\s+(?=[A-Z])"#)
    private static let rubricOptionListRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z])[A-H](?:,\s*[A-H])*(?:\s+or\s+[A-H])(?![A-Za-z])"#
    )
    private static let rubricOptionLetterRegex = try? NSRegularExpression(pattern: #"\b[A-H]\b"#)
    static let inlineBlankRegex = try? NSRegularExpression(pattern: #"(?<!\d)(\d{1,2})\s*_{2,}"#)

    private static let rubricRangeRegexes: [(NSRegularExpression, String)] = {
        [
            (#"\b(\d{1,2})-(\d{1,2})\b"#, "$1–$2"),
            (#"(?<![A-Za-z])([A-Z])-([A-Z])(?![A-Za-z])"#, "$1–$2"),
            (#"\b(i)-([ivx]+)\b"#, "$1–$2"),
        ].compactMap { p, t in (try? NSRegularExpression(pattern: p)).map { ($0, t) } }
    }()

    private static let tfngMarkerTriples: [(String, String, String, NSRegularExpression, NSRegularExpression, NSRegularExpression)] = {
        [("TRUE", "FALSE", "NOT GIVEN"), ("YES", "NO", "NOT GIVEN")].compactMap { a, b, c in
            guard let r1 = try? NSRegularExpression(pattern: #"\b"# + a + #"\s+(?=if\s+)"#),
                  let r2 = try? NSRegularExpression(pattern: #"\b"# + b + #"\s+(?=if\s+)"#),
                  let r3 = try? NSRegularExpression(pattern: #"\b"# + c + #"\s+(?=if\s+)"#)
            else { return nil }
            return (a, b, c, r1, r2, r3)
        }
    }()

    private static let rubricBoldRegexes: [NSRegularExpression] = {
        [
            #"ONE WORD AND/OR A NUMBER"#, #"NO MORE THAN (?:TWO|THREE) WORDS AND/OR A NUMBER"#,
            #"NO MORE THAN (?:TWO|THREE) WORDS"#, #"ONE WORD ONLY"#, #"A NUMBER ONLY"#,
            #"\b(?:TWO|THREE|FOUR|FIVE|SIX)\s+(?:letters|answers)\b"#, #"\b(?:TWO|THREE|FOUR|FIVE|SIX)\b"#,
            #"\bNB\b"#, #"\b(?:TRUE|FALSE|NOT GIVEN|YES|NO)\b"#,
            #"(?<![A-Za-z])[A-Z]\s*[-–—]\s*[A-Z](?![A-Za-z])"#, #"\b[ivx]+\s*[-–—]\s*[ivx]+\b"#,
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func nsRange(_ s: String, range: Range<String.Index>? = nil) -> NSRange {
        NSRange(range ?? s.startIndex..<s.endIndex, in: s)
    }

    private static func replace(_ s: String, regex: NSRegularExpression?, with template: String) -> String {
        regex?.stringByReplacingMatches(in: s, range: nsRange(s), withTemplate: template) ?? s
    }

    static func stripTrailingBlankUnderscores(_ raw: String) -> String {
        replace(raw, regex: trailingBlankUnderscoreRegex, with: "")
            .replacingOccurrences(of: " .", with: ".").replacingOccurrences(of: " ,", with: ",").trimmedReviewText
    }

    static func cleanGroupRubric(_ rawInstruction: String, fallbackQuestionText: String? = nil) -> String {
        var text = rawInstruction.collapsedReviewWhitespace.trimmedReviewText
        if (text.isEmpty || text.lowercased().hasSuffix("from the")), let fallback = fallbackQuestionText {
            let collapsed = fallback.collapsedReviewWhitespace
            let poolRange = listOfHeadingsPoolRegex?.firstMatch(in: collapsed, range: nsRange(collapsed))
                .flatMap { Range($0.range, in: collapsed) }
                ?? collapsed.range(of: "List of Headings", options: [.caseInsensitive, .backwards])
            if let r = poolRange, let cand = String(collapsed[..<r.lowerBound]).nonEmptyReview, cand.count > text.count { text = cand }
        }
        text = replace(text, regex: leadingQuestionsPrefixRegex, with: "")
        for p in [",", ".", "?", ":", ";"] { text = text.replacingOccurrences(of: " \(p)", with: p) }
        for (regex, template) in rubricRangeRegexes { text = replace(text, regex: regex, with: template) }
        return text.trimmedReviewText
    }

    static func splitRubricParagraphs(_ rubric: String) -> [String] {
        guard let trimmed = rubric.nonEmptyReview else { return [] }
        guard let ms = rubricSentenceGapRegex?.matches(in: trimmed, range: nsRange(trimmed)), !ms.isEmpty else { return [trimmed] }
        let abbrevs = ["e.g.", "i.e.", "mr.", "mrs.", "ms.", "dr.", "st.", "no."]
        var segments: [String] = []
        var start = trimmed.startIndex
        for match in ms {
            guard let gap = Range(match.range, in: trimmed),
                  !abbrevs.contains(where: trimmed[start..<gap.lowerBound].lowercased().hasSuffix) else { continue }
            if let piece = String(trimmed[start..<gap.lowerBound]).nonEmptyReview { segments.append(piece) }
            start = gap.upperBound
        }
        if let tail = String(trimmed[start...]).nonEmptyReview { segments.append(tail) }
        return segments.isEmpty ? [trimmed] : segments
    }

    static func parseTFNGRubric(_ rubric: String) -> TFNGRubricParts? {
        guard !rubric.isEmpty, rubric.count <= 4000 else { return nil }
        let end = rubric.endIndex
        func find(_ r: NSRegularExpression, from lo: String.Index) -> Range<String.Index>? {
            r.firstMatch(in: rubric, range: nsRange(rubric, range: lo..<end)).flatMap { Range($0.range, in: rubric) }
        }
        for (first, second, third, r1, r2, r3) in tfngMarkerTriples {
            guard let s1 = find(r1, from: rubric.startIndex), let s2 = find(r2, from: s1.upperBound),
                  let s3 = find(r3, from: s2.upperBound),
                  let d1 = String(rubric[s1.upperBound..<s2.lowerBound]).nonEmptyReview,
                  let d2 = String(rubric[s2.upperBound..<s3.lowerBound]).nonEmptyReview,
                  let d3 = String(rubric[s3.upperBound..<end]).nonEmptyReview else { continue }
            return TFNGRubricParts(
                intro: String(rubric[..<s1.lowerBound]).trimmedReviewText,
                legend: [.init(label: first, description: d1), .init(label: second, description: d2), .init(label: third, description: d3)]
            )
        }
        return nil
    }

    static func nsFormattedRubricAttributedString(_ rubric: String) -> NSAttributedString {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let mutable = NSMutableAttributedString(string: rubric, attributes: [
            .font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInkSecondary, .paragraphStyle: paragraph,
        ])
        let fullRange = nsRange(rubric)
        let strongAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk]
        for regex in rubricBoldRegexes {
            for m in regex.matches(in: rubric, range: fullRange) { mutable.addAttributes(strongAttrs, range: m.range) }
        }
        if let listRegex = rubricOptionListRegex, let letterRegex = rubricOptionLetterRegex {
            for lm in listRegex.matches(in: rubric, range: fullRange) {
                for m in letterRegex.matches(in: rubric, range: lm.range) { mutable.addAttributes(strongAttrs, range: m.range) }
            }
        }
        return mutable
    }

    static func nsInlineBlankAttributedString(
        lineText: String, validQuestionNumbers: Set<Int>, selectedQNum: Int?,
        baseFont: NSFont = DS.Font.nsBody, baseColor: NSColor = DS.Color.nsInk
    ) -> NSAttributedString {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: baseColor, .paragraphStyle: paragraph]
        guard let matches = inlineBlankRegex?.matches(in: lineText, range: nsRange(lineText)), !matches.isEmpty else {
            return NSAttributedString(string: lineText, attributes: baseAttrs)
        }
        let result = NSMutableAttributedString()
        func append(_ str: String, font: NSFont = baseFont, color: NSColor = baseColor, highlight: Bool = false) {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            if highlight { attrs[.backgroundColor] = DS.Color.nsAccentTint }
            result.append(NSAttributedString(string: str, attributes: attrs))
        }
        var cursor = lineText.startIndex
        for match in matches {
            guard match.numberOfRanges >= 2, let fullRange = Range(match.range, in: lineText),
                  let numRange = Range(match.range(at: 1), in: lineText), let qNum = Int(lineText[numRange]) else { continue }
            if cursor < fullRange.lowerBound { append(String(lineText[cursor..<fullRange.lowerBound])) }
            if validQuestionNumbers.contains(qNum) {
                let sel = selectedQNum == qNum
                append("\(qNum)", font: DS.Font.nsBodyStrong(tabular: true), color: sel ? DS.Color.nsAccent : baseColor, highlight: sel)
                append("\u{00A0}________", color: sel ? DS.Color.nsAccent : DS.Color.nsInkSecondary, highlight: sel)
            } else {
                append(String(lineText[fullRange]))
            }
            cursor = fullRange.upperBound
        }
        if cursor < lineText.endIndex { append(String(lineText[cursor...])) }
        return result
    }
}

enum QuestionPromptClue {
    private static let snippetTrimChars = CharacterSet(charactersIn: " ·•-–—:;")
    private static let blankRegex = try? NSRegularExpression(pattern: #"(?:^|\b)(\d{1,2})\s*_{2,}"#)
    private static let numberedRegex = try? NSRegularExpression(pattern: #"(?:^|\s)(\d{1,2})\s+(?=[A-Za-z0-9"'“‘(])"#)
    private static let rubricEndRegex = try? NSRegularExpression(
        pattern: #"(?:answer\s+sheet\.|for\s+each\s+answer\.|following\s+statements[^.\n]{0,160}\.)"#, options: [.caseInsensitive]
    )

    static func extract(qNum: Int, questionText: String) -> String {
        let cleaned = questionText.collapsedReviewWhitespace
        guard !cleaned.isEmpty else { return "" }
        if let hit = extractBlankSnippet(for: qNum, from: cleaned) ?? extractNumberedStatement(for: qNum, from: cleaned) { return hit }
        let lower = cleaned.lowercased()
        return (lower.hasPrefix("questions ") && lower.contains("write your answers")) ? "" : cleaned.truncatedReviewText(maxChars: 140)
    }

    private static func matchQNum(_ match: NSTextCheckingResult, in text: String) -> Int? {
        match.numberOfRanges >= 2 ? Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) } : nil
    }

    private static func extractBlankSnippet(for qNum: Int, from text: String) -> String? {
        guard let match = blankRegex?.matches(in: text, range: NSRange(text.startIndex..., in: text))
                  .first(where: { matchQNum($0, in: text) == qNum }),
              let blankRange = Range(match.range, in: text) else { return nil }
        var startIdx = rubricEndRegex?.matches(in: text, range: NSRange(text.startIndex..<blankRange.lowerBound, in: text))
            .last.flatMap { Range($0.range, in: text)?.upperBound } ?? text.startIndex
        var idx = startIdx
        while idx < blankRange.lowerBound {
            let next = text.index(after: idx)
            if "·•\n".contains(text[idx]) { startIdx = next }
            else if ".?!".contains(text[idx]) && next < blankRange.lowerBound && text[next] == " " { startIdx = text.index(after: next) }
            idx = next
        }
        var endIdx = text.endIndex
        idx = blankRange.upperBound
        while idx < text.endIndex {
            let next = text.index(after: idx)
            if "·•\n".contains(text[idx]) || (".?!".contains(text[idx]) && (next == text.endIndex || text[next] == " ")) {
                endIdx = "·•\n".contains(text[idx]) ? idx : next
                break
            }
            idx = next
        }
        return String(text[startIdx..<endIdx]).trimmingCharacters(in: snippetTrimChars)
            .collapsedReviewWhitespace.replacingOccurrences(of: " .", with: ".").replacingOccurrences(of: " ,", with: ",")
            .nonEmptyReview?.truncatedReviewText(maxChars: 150)
    }

    private static func extractNumberedStatement(for qNum: Int, from text: String) -> String? {
        guard let matches = numberedRegex?.matches(in: text, range: NSRange(text.startIndex..., in: text)),
              let chosen = matches.last(where: { matchQNum($0, in: text) == qNum }),
              let matchRange = Range(chosen.range, in: text) else { return nil }
        let nextEnd = matches.first { m in
            Range(m.range, in: text).map { $0.lowerBound >= matchRange.upperBound && matchQNum(m, in: text) == qNum + 1 } ?? false
        }.flatMap { Range($0.range, in: text)?.lowerBound } ?? text.endIndex
        let normalized = String(text[matchRange.upperBound..<nextEnd]).collapsedReviewWhitespace
        return normalized.count >= 6 ? normalized.truncatedReviewText(maxChars: 150) : nil
    }
}

// MARK: - Wrapping Flow Layout

struct ReviewFlowLayout: Layout {
    var horizontalSpacing: CGFloat = DS.Space.s2
    var verticalSpacing: CGFloat = DS.Space.s2

    struct Cache {
        var subviewCount = 0
        var boundedWidth: CGFloat?
        var boundedResult: CGSize = .zero
        var boundedSizes: [CGSize] = []
        var unconstrainedResult: CGSize?
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache(subviewCount: subviews.count)
        cache.boundedSizes.reserveCapacity(subviews.count)
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = makeCache(subviews: subviews) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let count = subviews.count
        guard count > 0 else { return .zero }
        if let width = proposal.width, width.isFinite {
            if cache.subviewCount == count, let cached = cache.boundedWidth, abs(cached - width) < 0.001 { return cache.boundedResult }
            cache.boundedSizes.removeAll(keepingCapacity: true)
            let result = CGSize(width: width, height: layoutRows(subviews, maxWidth: width) { cache.boundedSizes.append($0) }.1)
            (cache.subviewCount, cache.boundedWidth, cache.boundedResult) = (count, width, result)
            return result
        }
        if proposal.width == nil, cache.subviewCount == count, let cached = cache.unconstrainedResult { return cached }
        let laid = layoutRows(subviews, maxWidth: proposal.width ?? .greatestFiniteMagnitude)
        let result = CGSize(width: proposal.width ?? laid.0, height: laid.1)
        if proposal.width == nil { (cache.subviewCount, cache.unconstrainedResult) = (count, result) }
        return result
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }
        let useCached = cache.subviewCount == subviews.count && cache.boundedSizes.count == subviews.count
            && (cache.boundedWidth.map { abs($0 - bounds.width) < 0.001 } ?? false)
        _ = layoutRows(
            subviews, origin: bounds.origin, maxWidth: bounds.width,
            cachedSizes: useCached ? cache.boundedSizes : nil, place: true
        )
    }

    private func layoutRows(
        _ subviews: Subviews, origin: CGPoint = .zero, maxWidth: CGFloat,
        cachedSizes: [CGSize]? = nil, place: Bool = false, onMeasure: (CGSize) -> Void = { _ in }
    ) -> (CGFloat, CGFloat) {
        let subProposal = ProposedViewSize(width: maxWidth, height: nil)
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            let size = cachedSizes?[idx] ?? subview.sizeThatFits(subProposal)
            onMeasure(size)
            if x > 0 && x + horizontalSpacing + size.width > maxWidth {
                y += rowH + verticalSpacing
                x = 0
                rowH = 0
            }
            if x > 0 { x += horizontalSpacing }
            let placedW = place ? min(size.width, maxWidth) : size.width
            if place { subview.place(at: CGPoint(x: origin.x + x, y: origin.y + y), proposal: .init(width: placedW, height: size.height)) }
            x += placedW
            rowH = max(rowH, size.height)
            maxW = max(maxW, x)
        }
        return (maxW, rowH > 0 ? y + rowH : 0)
    }
}

// MARK: - Shared Off-Main-Thread Local Image Cache

struct ReviewDecodedBitmap: Sendable {
    let cgImage: CGImage
    let logicalSize: CGSize
    let byteCost: Int
}

enum ReviewLocalImageCache {
    private final class Store: @unchecked Sendable {
        let imageCache = NSCache<NSString, NSImage>()
        private let lock = NSLock()
        private var keyMap: [String: String] = [:]

        init() {
            imageCache.countLimit = 12
            imageCache.totalCostLimit = 16 * 1024 * 1024
            ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.purge() }
        }

        func purge() {
            imageCache.removeAllObjects()
            lock.withLock { keyMap.removeAll(keepingCapacity: false) }
        }

        func warm(for requestKey: String) -> NSImage? {
            lock.withLock { keyMap[requestKey] }.flatMap { imageCache.object(forKey: $0 as NSString) }
        }

        func recordKey(_ versionedKey: String, for requestKey: String) {
            lock.withLock {
                if keyMap.count > 64 { keyMap.removeAll(keepingCapacity: true) }
                keyMap[requestKey] = versionedKey
            }
        }
    }

    private static let store = Store()
    private static func positive(_ value: CGFloat?) -> CGFloat? { value.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } }
    private static func pixelBucket(for cap: CGFloat?) -> Int { positive(cap).map { Int($0.rounded()) } ?? 0 }
    private static func requestKey(_ path: String, cap: CGFloat?) -> String {
        let px = pixelBucket(for: cap)
        return px > 0 ? "\(path)|px\(px)" : path
    }

    static func warmCachedImage(forResolvedPath path: String, maxPixelDimension: CGFloat? = nil) -> NSImage? {
        store.warm(for: requestKey(path, cap: maxPixelDimension))
    }

    static func versionedKey(forResolvedPath path: String, maxPixelDimension: CGFloat? = nil) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(path)|\(mtime.isFinite ? Int64((mtime * 1000.0).rounded()) : 0)|\(size)|px\(pixelBucket(for: maxPixelDimension))"
    }

    static func decodeBitmap(fromPath path: String, maxPixelDimension: CGFloat? = nil) -> ReviewDecodedBitmap? {
        let url = URL(fileURLWithPath: path)
        let cap = positive(maxPixelDimension)
        func make(_ cg: CGImage, size: CGSize?) -> ReviewDecodedBitmap {
            ReviewDecodedBitmap(
                cgImage: cg, logicalSize: size ?? CGSize(width: cg.width, height: cg.height),
                byteCost: max(1, cg.bytesPerRow * cg.height)
            )
        }
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            func prop(_ key: CFString, _ fallback: CGFloat = 0) -> CGFloat { positive(props?[key] as? CGFloat) ?? fallback }
            let (pw, ph) = (prop(kCGImagePropertyPixelWidth), prop(kCGImagePropertyPixelHeight))
            let (dpiW, dpiH) = (prop(kCGImagePropertyDPIWidth, 72), prop(kCGImagePropertyDPIHeight, 72))
            let downsample = cap.map { max(pw, ph) > $0 } ?? false
            let cgImage: CGImage? = (downsample ? cap : nil).flatMap {
                CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Int($0.rounded()),
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
            } ?? CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
            if let cgImage {
                let logical = (!downsample && pw > 0 && ph > 0) ? CGSize(width: pw / (dpiW / 72), height: ph / (dpiH / 72)) : nil
                return make(cgImage, size: logical)
            }
        }
        guard let fallback = NSImage(contentsOf: url),
              let cgImage = fallback.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let logical = (positive(fallback.size.width) != nil && positive(fallback.size.height) != nil) ? fallback.size : nil
        return make(cgImage, size: logical)
    }

    @MainActor
    static func loadImage(fromResolvedPath path: String, maxPixelDimension: CGFloat? = nil) async -> NSImage? {
        let reqKey = requestKey(path, cap: maxPixelDimension)
        let decoded: (key: String, bitmap: ReviewDecodedBitmap?)? = await Task.detached(priority: .userInitiated) {
            guard let key = versionedKey(forResolvedPath: path, maxPixelDimension: maxPixelDimension) else { return nil }
            if store.imageCache.object(forKey: key as NSString) != nil { return (key, nil) }
            return decodeBitmap(fromPath: path, maxPixelDimension: maxPixelDimension).map { (key, $0) }
        }.value
        guard let decoded else { return nil }
        let image: NSImage
        if let existing = store.imageCache.object(forKey: decoded.key as NSString) {
            image = existing
        } else if let bitmap = decoded.bitmap {
            image = NSImage(cgImage: bitmap.cgImage, size: bitmap.logicalSize)
            store.imageCache.setObject(image, forKey: decoded.key as NSString, cost: max(0, bitmap.byteCost))
        } else {
            return nil
        }
        store.recordKey(decoded.key, for: reqKey)
        return image
    }
}

// MARK: - Scroll-Proximity Reading Focus Helpers

private struct ScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ReviewScrollActivitySentinel: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    var onScrollActivity: (() -> Void)?
    @State private var lastReportedY: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: ScrollOffsetPreferenceKey.self, value: proxy.frame(in: .named(coordinateSpaceName)).minY)
        }
        .frame(height: 0)
        .onPreferenceChange(ScrollOffsetPreferenceKey.self) { minY in
            guard minY.isFinite else { return }
            if let prev = lastReportedY, abs(prev - minY) >= 1.0 {
                onScrollActivity?()
                coordinator.reportScrollActivity()
            }
            lastReportedY = minY
        }
    }
}

struct ReviewScrollFocusRowReporter: View {
    let rowId: AnyHashable
    let coordinateSpaceName: String
    let viewportHeight: CGFloat
    let coordinator: ScrollReadingFocusCoordinator?

    private static func bucket(_ value: CGFloat) -> Int {
        value.isFinite ? Int((min(max(value, -100_000), 100_000) / 4).rounded()) : 0
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = proxy.frame(in: .named(coordinateSpaceName))
            let key = SIMD3(Self.bucket(rect.minY), Self.bucket(rect.height), Self.bucket(viewportHeight))
            let report = {
                guard rect.minY.isFinite, rect.height.isFinite, viewportHeight.isFinite else { return }
                coordinator?.reportRowFrame(id: rowId, frame: rect, viewportHeight: viewportHeight)
            }
            Color.clear.onAppear(perform: report).onChange(of: key) { _, _ in report() }
                .onDisappear { coordinator?.removeRowFrame(id: rowId) }
        }
    }
}
