import AppKit
import IELTSData
import SwiftUI

public struct SourceTextBlock: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public var label: String? = nil
    public var speaker: String? = nil
    public let text: String
    public var timestampSec: Double? = nil
}

public struct SourceTextHighlightState: Equatable, Sendable {
    public var activeBlockId: String? = nil
    public var evidenceQuote: String? = nil
    public var secondaryQuotes: [String] = []
    public var paraphraseSources: [String] = []
    public var playbackBlockId: String? = nil
    public var clippedTexts: [String] = []
}

public typealias SourceTextSelection = ReviewClipSelectionPayload

public struct SourceTextScrollRequest: Equatable, Sendable {
    public var token = UUID()
    public let blockId: String
    public var quote: String? = nil
}

@MainActor
public final class SourceTextSurfaceController: ObservableObject {
    fileprivate weak var coordinator: SourceTextSurface.Coordinator?
    fileprivate var latestPlaybackBlockId: String?

    public func clearSelection() { coordinator?.clearSelection() }
    public func lookUpCurrentSelection(fallbackText: String? = nil) { coordinator?.lookUpCurrentSelection(fallbackText: fallbackText) }
    public func resumePlaybackAutoScroll() { coordinator?.resumePlaybackAutoScroll() }

    public func setPlaybackBlockId(_ blockId: String?) {
        latestPlaybackBlockId = blockId
        coordinator?.setImperativePlaybackBlockId(blockId)
    }
}

public struct SourceTextSurface: NSViewRepresentable {
    public var title: String? = nil
    public let blocks: [SourceTextBlock]
    public var highlightState = SourceTextHighlightState()
    public var scrollRequest: SourceTextScrollRequest? = nil
    public var controller: SourceTextSurfaceController? = nil
    public var topContentInset: CGFloat = DS.Space.splitInset
    public var onTapTimestamp: ((Double) -> Void)? = nil
    public var onSelectionChanged: ((SourceTextSelection?) -> Void)? = nil
    public var onQuickClipShortcut: ((SourceTextSelection) -> Void)? = nil
    public var onTapBlock: ((String) -> Void)? = nil

    public func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = DS.Color.nsCanvas

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = SourceNSTextView(frame: .zero, textContainer: textContainer)
        textView.configureDefaults(topContentInset: topContentInset)
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        scrollView.documentView = textView
        context.coordinator.attach(scrollView: scrollView, textView: textView)
        bindController(context.coordinator)
        context.coordinator.sync(with: self, isInitial: true)
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        bindController(context.coordinator)
        context.coordinator.sync(with: self, isInitial: false)
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown(scrollView: nsView)
    }

    private func bindController(_ coordinator: Coordinator) {
        guard let controller, controller.coordinator !== coordinator else { return }
        controller.coordinator = coordinator
        coordinator.seedImperativePlaybackBlockId(controller.latestPlaybackBlockId)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        private var parent: SourceTextSurface
        private weak var scrollView: NSScrollView?
        private weak var textView: SourceNSTextView?
        private var renderedTitle: String?
        private var renderedTopInset: CGFloat = DS.Space.splitInset
        private var renderedBlocks: [SourceTextBlock] = []
        private var appliedHighlightState = SourceTextHighlightState()
        private var imperativePlaybackBlockId: String?
        private var lastHandledScrollToken: UUID?
        private var blockRecords: [BlockRangeRecord] = []
        private var blockIndexById: [String: Int] = [:]
        private var appliedDecoratedRanges: [NSRange] = []
        private var cachedClippedGeneration = -1
        private var cachedClippedMatcher: ClippedTextMatcher?
        private var cachedClippedRanges: [NSRange] = []
        private var lastManualScrollDate: Date = .distantPast
        private var activeProgrammaticScrolls = 0
        private var documentGeneration = 0
        private var liveScrollObserver: NSObjectProtocol?

        private static let timestampLinkScheme = "ielts-source-ts"

        private static func blocksAreIdentical(_ lhs: [SourceTextBlock], _ rhs: [SourceTextBlock]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            guard !lhs.isEmpty else { return true }
            let sameBuf = lhs.withUnsafeBufferPointer { lb in
                rhs.withUnsafeBufferPointer { rb in lb.baseAddress != nil && lb.baseAddress == rb.baseAddress }
            }
            return sameBuf || lhs == rhs
        }

        init(parent: SourceTextSurface) {
            self.parent = parent
            super.init()
        }

        deinit { if let observer = liveScrollObserver { NotificationCenter.default.removeObserver(observer) } }

        private func resetDocumentCaches() {
            blockRecords = []
            blockIndexById = [:]
            appliedDecoratedRanges = []
            cachedClippedGeneration = -1
            cachedClippedMatcher = nil
            cachedClippedRanges = []
        }

        fileprivate func teardown(scrollView: NSScrollView) {
            documentGeneration &+= 1
            activeProgrammaticScrolls = 0
            if let observer = liveScrollObserver {
                NotificationCenter.default.removeObserver(observer)
                liveScrollObserver = nil
            }
            if let tv = textView ?? (scrollView.documentView as? SourceNSTextView) {
                if tv.window?.firstResponder === tv { tv.window?.makeFirstResponder(nil) }
                tv.delegate = nil
                tv.coordinator = nil
                tv.blockHighlights = []
                tv.inlineHighlights = []
                tv.textStorage?.setAttributedString(NSAttributedString())
            }
            renderedBlocks = []
            resetDocumentCaches()
            if parent.controller?.coordinator === self { parent.controller?.coordinator = nil }
            textView = nil
            self.scrollView = nil
        }

        private func effectiveHighlightState(from state: SourceTextHighlightState) -> SourceTextHighlightState {
            var resolved = state
            if resolved.playbackBlockId == nil, let imperativePlaybackBlockId { resolved.playbackBlockId = imperativePlaybackBlockId }
            return resolved
        }

        fileprivate func seedImperativePlaybackBlockId(_ blockId: String?) { imperativePlaybackBlockId = blockId }

        fileprivate func setImperativePlaybackBlockId(_ blockId: String?) {
            guard imperativePlaybackBlockId != blockId else { return }
            imperativePlaybackBlockId = blockId
            guard parent.highlightState.playbackBlockId == nil else { return }
            let nextState = effectiveHighlightState(from: parent.highlightState)
            guard nextState.playbackBlockId != appliedHighlightState.playbackBlockId else { return }
            applyHighlights(targetState: nextState, forceFullReapply: false)
            if let blockId, !blockId.isEmpty { autoFollowPlaybackBlockIfPermitted(blockId) }
        }

        fileprivate func attach(scrollView: NSScrollView, textView: SourceNSTextView) {
            self.scrollView = scrollView
            self.textView = textView
            if let existing = liveScrollObserver { NotificationCenter.default.removeObserver(existing) }
            liveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.activeProgrammaticScrolls == 0 else { return }
                    self.lastManualScrollDate = Date()
                    self.parent.onSelectionChanged?(nil)
                }
            }
        }

        func sync(with newParent: SourceTextSurface, isInitial: Bool) {
            let previousHighlight = appliedHighlightState
            let contentChanged = isInitial || renderedTitle != newParent.title
                || !Self.blocksAreIdentical(renderedBlocks, newParent.blocks)
            if renderedTopInset != newParent.topContentInset {
                renderedTopInset = newParent.topContentInset
                textView?.textContainerInset = NSSize(width: DS.Space.splitInset, height: newParent.topContentInset)
                textView?.invalidateHighlightGeometryCache()
            }
            let nextHighlight = effectiveHighlightState(from: newParent.highlightState)
            let scrollTokenChanged = newParent.scrollRequest != nil && newParent.scrollRequest?.token != lastHandledScrollToken
            parent = newParent

            if contentChanged {
                rebuildDocument()
                applyHighlights(targetState: nextHighlight, forceFullReapply: true)
            } else if isInitial || previousHighlight != nextHighlight {
                applyHighlights(targetState: nextHighlight, forceFullReapply: false)
            }

            if scrollTokenChanged, let req = newParent.scrollRequest {
                lastHandledScrollToken = req.token
                scrollToTarget(blockId: req.blockId, quote: req.quote, animated: !isInitial)
            } else if isInitial, let activeId = nextHighlight.activeBlockId, !activeId.isEmpty {
                let gen = documentGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.documentGeneration == gen else { return }
                    self.scrollToTarget(blockId: activeId, quote: nextHighlight.evidenceQuote, animated: false)
                }
            } else if previousHighlight.activeBlockId != nextHighlight.activeBlockId
                        || previousHighlight.evidenceQuote != nextHighlight.evidenceQuote,
                      let activeId = nextHighlight.activeBlockId, !activeId.isEmpty {
                scrollToTarget(blockId: activeId, quote: nextHighlight.evidenceQuote, animated: true)
            } else if previousHighlight.playbackBlockId != nextHighlight.playbackBlockId,
                      let playbackId = nextHighlight.playbackBlockId, !playbackId.isEmpty {
                autoFollowPlaybackBlockIfPermitted(playbackId)
            }
        }

        func clearSelection() {
            guard let textView else { return }
            if textView.selectedRange().length > 0 { textView.setSelectedRange(NSRange(location: 0, length: 0)) }
            if textView.window?.firstResponder === textView { textView.window?.makeFirstResponder(nil) }
            parent.onSelectionChanged?(nil)
        }

        func lookUpCurrentSelection(fallbackText: String? = nil) {
            guard let textView, let anchor = GlyphHighlightGeometry.selectionLookupAnchor(
                in: textView, fallbackText: fallbackText, requireVisibleRect: false
            ) else { return }
            LocalDictionaryPopoverPresenter.shared.present(term: anchor.term, relativeTo: anchor.rect, of: textView)
        }

        func resumePlaybackAutoScroll() {
            lastManualScrollDate = .distantPast
            if let playbackId = appliedHighlightState.playbackBlockId, !playbackId.isEmpty {
                scrollToTarget(blockId: playbackId, quote: nil, animated: true)
            }
        }

        func scrollToTarget(blockId: String, quote: String?, animated: Bool) {
            guard let textView, let scrollView, let recordIndex = blockIndexById[blockId] else { return }
            let record = blockRecords[recordIndex]
            let targetRange = quote?.nonEmptyReview.flatMap { findSubstringRange($0, inside: record) } ?? record.fullRange
            guard let rect = GlyphHighlightGeometry.boundingRect(forCharacterRange: targetRange, in: textView) else { return }
            let clipView = scrollView.contentView
            let visibleH = clipView.bounds.height
            let docH = max(textView.frame.height, rect.maxY + textView.textContainerInset.height * 2)
            guard visibleH.isFinite, visibleH > 0, docH.isFinite, rect.minY.isFinite else { return }
            let desiredY = min(max(0, rect.minY - visibleH * 0.30), max(0, docH - visibleH))
            guard desiredY.isFinite else { return }

            activeProgrammaticScrolls += 1
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.24
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: desiredY))
                }, completionHandler: { [weak self, weak scrollView, weak clipView] in
                    Task { @MainActor [weak self, weak scrollView, weak clipView] in
                        if let scrollView, let clipView { scrollView.reflectScrolledClipView(clipView) }
                        if let self { self.activeProgrammaticScrolls = max(0, self.activeProgrammaticScrolls - 1) }
                    }
                })
            } else {
                clipView.scroll(to: NSPoint(x: 0, y: desiredY))
                scrollView.reflectScrolledClipView(clipView)
                activeProgrammaticScrolls = max(0, activeProgrammaticScrolls - 1)
            }
        }

        private func rebuildDocument() {
            guard let textView, let textStorage = textView.textStorage else { return }
            documentGeneration &+= 1
            renderedTitle = parent.title
            renderedTopInset = parent.topContentInset
            renderedBlocks = parent.blocks
            textView.documentGeneration = documentGeneration
            resetDocumentCaches()
            blockRecords.reserveCapacity(parent.blocks.count)
            blockIndexById = Dictionary(minimumCapacity: parent.blocks.count)

            let document = NSMutableAttributedString()
            func append(_ str: String, font: NSFont, color: NSColor? = nil, para: NSParagraphStyle, link: URL? = nil) {
                var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: para]
                if let color { attrs[.foregroundColor] = color }
                if let link { attrs[.link] = link }
                document.append(NSAttributedString(string: str, attributes: attrs))
            }

            if let rawTitle = parent.title?.nonEmptyReview {
                let titlePara = NSMutableParagraphStyle()
                titlePara.lineSpacing = DS.Font.lineSpacingTitle
                titlePara.paragraphSpacing = DS.Space.s6
                append(rawTitle + "\n", font: DS.Font.nsTitle, color: DS.Color.nsInk, para: titlePara)
            }

            let timestampFont = DS.Font.nsBody(tabular: true)
            let gutterWidth = DS.Space.hangingGutter
            let hasAnyGutter = parent.blocks.contains { $0.label?.nonEmptyReview != nil }
            textView.hasHangingGutter = hasAnyGutter
            let styles = [(true, false), (false, false), (true, true), (false, true)].map { hasLabel, isLast -> NSParagraphStyle in
                let style = NSMutableParagraphStyle()
                style.minimumLineHeight = DS.Font.lh28
                style.paragraphSpacing = isLast ? DS.Space.s9 : DS.Space.s4
                if hasAnyGutter {
                    style.headIndent = gutterWidth
                    style.tabStops = [NSTextTab(textAlignment: .left, location: gutterWidth)]
                    style.firstLineHeadIndent = hasLabel ? 0 : gutterWidth
                }
                return style
            }

            for (idx, block) in parent.blocks.enumerated() {
                let isLast = idx == parent.blocks.count - 1
                let fullStart = document.length
                let trimmedLabel = hasAnyGutter ? block.label?.nonEmptyReview : nil
                let para = styles[(isLast ? 2 : 0) + (trimmedLabel != nil ? 0 : 1)]

                var labelRange: NSRange?
                if let trimmedLabel {
                    let labelStart = document.length
                    let link: URL? = block.timestampSec != nil ? {
                        let enc = block.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? block.id
                        return URL(string: "\(Self.timestampLinkScheme)://block?id=\(enc)")
                    }() : nil
                    append(
                        trimmedLabel, font: link != nil ? timestampFont : DS.Font.nsBodyStrong,
                        color: DS.Color.nsInkSecondary, para: para, link: link
                    )
                    labelRange = NSRange(location: labelStart, length: document.length - labelStart)
                    append("\t", font: DS.Font.nsReading, para: para)
                }

                let contentStart = document.length
                if let speaker = block.speaker?.nonEmptyReview {
                    let prefix = speaker.hasSuffix(":") ? "\(speaker) " : "\(speaker): "
                    append(prefix, font: DS.Font.nsReadingStrong, color: DS.Color.nsInk, para: para)
                }
                let textStart = document.length
                append(block.text, font: DS.Font.nsReading, color: DS.Color.nsInk, para: para)
                let docEnd = document.length
                if !isLast { append("\n", font: DS.Font.nsReading, para: para) }

                blockIndexById[block.id] = blockRecords.count
                blockRecords.append(BlockRangeRecord(
                    blockId: block.id, text: block.text, preparedHaystack: ClippedTextMatcher.PreparedHaystack(block.text),
                    timestampSec: block.timestampSec, fullRange: NSRange(location: fullStart, length: docEnd - fullStart),
                    labelRange: labelRange, contentRange: NSRange(location: contentStart, length: docEnd - contentStart),
                    textRange: NSRange(location: textStart, length: docEnd - textStart)
                ))
            }
            textStorage.setAttributedString(document)
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }

        private func applyHighlights(targetState next: SourceTextHighlightState, forceFullReapply: Bool) {
            guard let textView, let textStorage = textView.textStorage else { return }
            let previous = appliedHighlightState
            appliedHighlightState = next
            let savedSelection = textView.selectedRange()
            let docLength = textStorage.length

            let onlyPlaybackChanged = !forceFullReapply
                && previous.activeBlockId == next.activeBlockId && previous.evidenceQuote == next.evidenceQuote
                && previous.secondaryQuotes == next.secondaryQuotes && previous.paraphraseSources == next.paraphraseSources
                && previous.clippedTexts == next.clippedTexts && previous.playbackBlockId != next.playbackBlockId

            textStorage.beginEditing()
            if onlyPlaybackChanged {
                updateLabelTint(forBlockId: previous.playbackBlockId, in: textStorage)
                updateLabelTint(forBlockId: next.playbackBlockId, in: textStorage)
            } else {
                for range in appliedDecoratedRanges where GlyphHighlightGeometry.isValidRange(range, inLength: docLength) {
                    textStorage.removeAttribute(.backgroundColor, range: range)
                    DS.TextMark.clearUnderlineAttributes(in: textStorage, range: range)
                }
                appliedDecoratedRanges.removeAll(keepingCapacity: true)
                for id in [previous.activeBlockId, previous.playbackBlockId, next.activeBlockId, next.playbackBlockId] {
                    updateLabelTint(forBlockId: id, in: textStorage)
                }

                func decorate(_ ranges: [NSRange], with attrs: [NSAttributedString.Key: Any]) {
                    for r in ranges where GlyphHighlightGeometry.isValidRange(r, inLength: docLength) {
                        textStorage.addAttributes(attrs, range: r)
                        appliedDecoratedRanges.append(r)
                    }
                }
                let paraphraseRanges = next.paraphraseSources.compactMap {
                    $0.nonEmptyReview.flatMap { findBestSubstringRange($0, preferredBlockId: next.activeBlockId) }
                }
                decorate(paraphraseRanges, with: DS.TextMark.paraphrase(active: false).nsAttributes())
                decorate(resolvedClippedRanges(for: next.clippedTexts, docLength: docLength), with: DS.TextMark.saved.nsAttributes())

                let inlineQueries = next.secondaryQuotes.map { ($0, false) } + (next.evidenceQuote.map { [($0, true)] } ?? [])
                let inlineVisuals: [SourceVisualHighlight] = inlineQueries.compactMap { query, primary in
                    guard let range = query.nonEmptyReview.flatMap({ findBestSubstringRange($0, preferredBlockId: next.activeBlockId) }),
                          GlyphHighlightGeometry.isValidRange(range, inLength: docLength) else { return nil }
                    return .init(range: range, isPrimary: primary)
                }
                if textView.inlineHighlights != inlineVisuals { textView.inlineHighlights = inlineVisuals }
            }
            textStorage.endEditing()

            let blockIds: [(String?, Bool)] = [(next.activeBlockId, true)]
                + (next.playbackBlockId != next.activeBlockId ? [(next.playbackBlockId, false)] : [])
            let visuals: [SourceVisualHighlight] = blockIds.compactMap { id, primary in
                guard let id, let idx = blockIndexById[id] else { return nil }
                let range = blockRecords[idx].contentRange
                return (GlyphHighlightGeometry.isValidRange(range, inLength: docLength) && range.length > 0)
                    ? .init(range: range, isPrimary: primary) : nil
            }
            if textView.blockHighlights != visuals { textView.blockHighlights = visuals }
            textView.setNeedsDisplay(textView.visibleRect)

            if GlyphHighlightGeometry.isValidRange(savedSelection, inLength: textStorage.length),
               textView.selectedRange() != savedSelection {
                textView.setSelectedRange(savedSelection)
            }
        }

        private func updateLabelTint(forBlockId blockId: String?, in textStorage: NSTextStorage) {
            guard let blockId, let idx = blockIndexById[blockId], let labelRange = blockRecords[idx].labelRange,
                  GlyphHighlightGeometry.isValidRange(labelRange, inLength: textStorage.length)
            else { return }
            let isActive = blockId == appliedHighlightState.activeBlockId || blockId == appliedHighlightState.playbackBlockId
            textStorage.addAttribute(.foregroundColor, value: isActive ? DS.Color.nsAccent : DS.Color.nsInkSecondary, range: labelRange)
        }

        private func autoFollowPlaybackBlockIfPermitted(_ blockId: String) {
            guard Date().timeIntervalSince(lastManualScrollDate) >= 3.0, let textView, let scrollView,
                  let idx = blockIndexById[blockId],
                  let rect = GlyphHighlightGeometry.boundingRect(forCharacterRange: blockRecords[idx].fullRange, in: textView)
            else { return }
            let visible = scrollView.contentView.bounds
            if rect.minY < visible.minY + visible.height * 0.18 || rect.maxY > visible.minY + visible.height * 0.75 {
                scrollToTarget(blockId: blockId, quote: nil, animated: true)
            }
        }

        public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == Self.timestampLinkScheme else { return false }
            let queryId = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "id" })?.value?.nonEmptyReview
            guard let blockId = queryId ?? url.host?.removingPercentEncoding,
                  let idx = blockIndexById[blockId], let sec = blockRecords[idx].timestampSec
            else { return false }
            parent.onTapTimestamp?(sec)
            return true
        }

        fileprivate func didFinishSelection(in textView: SourceNSTextView) {
            parent.onSelectionChanged?(buildCurrentSelection(from: textView))
        }
        fileprivate func blockText(at charIndex: Int) -> String? { recordContaining(charIndex: charIndex)?.text.nonEmptyReview }
        fileprivate func contextSentence(from textView: SourceNSTextView) -> String? {
            buildCurrentSelection(from: textView)?.contextSentence.nonEmptyReview
        }

        fileprivate func didClickCharacterIndex(_ charIndex: Int) {
            parent.onSelectionChanged?(nil)
            if let record = recordContaining(charIndex: charIndex) { parent.onTapBlock?(record.blockId) }
        }

        fileprivate func triggerQuickClip(from textView: SourceNSTextView, wholeSentence: Bool = false) {
            guard let sel = buildCurrentSelection(from: textView) else { return }
            if wholeSentence {
                guard let sentence = sel.contextSentence.nonEmptyReview else { return }
                parent.onQuickClipShortcut?(SourceTextSelection(
                    selectedText: sentence, contextSentence: sentence, highlightStart: 0, highlightEnd: sentence.count,
                    blockId: sel.blockId, anchorRect: sel.anchorRect
                ))
            } else {
                parent.onQuickClipShortcut?(sel)
            }
        }

        private func buildCurrentSelection(from textView: NSTextView) -> SourceTextSelection? {
            guard let scrollView else { return nil }
            let selRange = textView.selectedRange()
            let nsString = textView.string as NSString
            guard selRange.length > 0, GlyphHighlightGeometry.isValidRange(selRange, inLength: nsString.length),
                  let trimmedSelected = ReviewSentenceExtractor.normalizeSpaces(nsString.substring(with: selRange)).nonEmptyReview
            else { return nil }

            let trimmedRange = GlyphHighlightGeometry.trimmedWhitespaceRange(selRange, in: nsString) ?? selRange
            let blockRecord = recordContaining(charIndex: trimmedRange.location)
            let res: ReviewSentenceExtractor.Result = if let record = blockRecord, trimmedRange.length > 0,
               trimmedRange.location >= record.textRange.location,
               trimmedRange.location + trimmedRange.length <= record.textRange.location + record.textRange.length {
                ReviewSentenceExtractor.extract(
                    selectedRange: NSRange(location: trimmedRange.location - record.textRange.location, length: trimmedRange.length),
                    in: record.text
                )
            } else {
                .init(contextSentence: trimmedSelected, highlightStart: 0, highlightEnd: trimmedSelected.count)
            }
            return SourceTextSelection(
                selectedText: trimmedSelected, contextSentence: res.contextSentence, highlightStart: res.highlightStart,
                highlightEnd: res.highlightEnd, blockId: blockRecord?.blockId,
                anchorRect: GlyphHighlightGeometry.popoverAnchorRect(
                    forCharacterRange: selRange, in: textView, relativeTo: scrollView, preferFirstLineRect: true
                )
            )
        }

        private func resolvedClippedRanges(for clippedTexts: [String], docLength: Int) -> [NSRange] {
            let matcher = ClippedTextMatcher.shared(for: clippedTexts)
            if cachedClippedGeneration == documentGeneration && cachedClippedMatcher === matcher { return cachedClippedRanges }
            let computed = matcher.isEmpty ? [] : matcher.entries.flatMap { entry in
                findAllClippedRanges(for: entry, matcher: matcher, maxMatches: 3)
                    .filter { GlyphHighlightGeometry.isValidRange($0, inLength: docLength) }
            }
            cachedClippedGeneration = documentGeneration
            cachedClippedMatcher = matcher
            cachedClippedRanges = computed
            return computed
        }

        private func recordContaining(charIndex: Int) -> BlockRangeRecord? {
            var lo = 0
            var hi = blockRecords.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                let record = blockRecords[mid]
                let start = record.fullRange.location
                if charIndex < start { hi = mid - 1 }
                else if charIndex > start + record.fullRange.length { lo = mid + 1 }
                else { return record }
            }
            return nil
        }

        private func findBestSubstringRange(_ query: String, preferredBlockId: String?) -> NSRange? {
            guard let trimmed = query.nonEmptyReview else { return nil }
            if let preferredBlockId, let idx = blockIndexById[preferredBlockId],
               let hit = findSubstringRange(trimmed, inside: blockRecords[idx]) { return hit }
            for record in blockRecords {
                if let hit = findSubstringRange(trimmed, inside: record) { return hit }
            }
            return nil
        }

        private func findAllClippedRanges(
            for entry: ClippedTextMatcher.CompiledNeedle, matcher: ClippedTextMatcher, maxMatches: Int
        ) -> [NSRange] {
            guard maxMatches > 0 else { return [] }
            var hits: [NSRange] = []
            var localMatches: [NSRange] = []
            localMatches.reserveCapacity(maxMatches)
            for record in blockRecords {
                if hits.count >= maxMatches { break }
                localMatches.removeAll(keepingCapacity: true)
                matcher.appendMatches(for: entry, in: record.preparedHaystack, maxMatches: maxMatches - hits.count, into: &localMatches)
                if !localMatches.isEmpty {
                    hits.append(contentsOf: localMatches.map {
                        NSRange(location: record.textRange.location + $0.location, length: $0.length)
                    })
                    continue
                }
                if entry.hasWhitespace, let regex = SourceTextRegexCache.shared.flexibleWhitespaceRegex(for: entry.rawTrimmed) {
                    let haystack = record.text
                for match in regex.matches(in: haystack, range: NSRange(haystack.startIndex..<haystack.endIndex, in: haystack))
                    where hits.count < maxMatches {
                    guard match.range.location != NSNotFound, let range = Range(match.range, in: haystack) else { continue }
                    let leadingOK = !entry.checkLeading || range.lowerBound == haystack.startIndex
                        || !ReviewSelectableTextView.isASCIIWordChar(haystack[haystack.index(before: range.lowerBound)])
                    let trailingOK = !entry.checkTrailing || range.upperBound == haystack.endIndex
                        || !ReviewSelectableTextView.isASCIIWordChar(haystack[range.upperBound])
                    if leadingOK && trailingOK {
                        hits.append(NSRange(location: record.textRange.location + match.range.location, length: match.range.length))
                    }
                }
                }
            }
            return hits
        }

        private func findSubstringRange(_ trimmed: String, inside record: BlockRangeRecord) -> NSRange? {
            let haystack = record.text
            guard !trimmed.isEmpty, !haystack.isEmpty else { return nil }
            if let range = haystack.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) {
                let ns = NSRange(range, in: haystack)
                return NSRange(location: record.textRange.location + ns.location, length: ns.length)
            }
            guard let regex = SourceTextRegexCache.shared.flexibleWhitespaceRegex(for: trimmed),
                  let match = regex.firstMatch(in: haystack, range: NSRange(haystack.startIndex..<haystack.endIndex, in: haystack)),
                  match.range.location != NSNotFound
            else { return nil }
            return NSRange(location: record.textRange.location + match.range.location, length: match.range.length)
        }
    }
}

private struct BlockRangeRecord {
    let blockId: String
    let text: String
    let preparedHaystack: ClippedTextMatcher.PreparedHaystack
    let timestampSec: Double?
    let fullRange: NSRange
    let labelRange: NSRange?
    let contentRange: NSRange
    let textRange: NSRange
}

private final class SourceTextRegexCache: @unchecked Sendable {
    static let shared = SourceTextRegexCache()
    private let cache = ReviewBoundedCache<String, NSRegularExpression>(countLimit: 128)

    func flexibleWhitespaceRegex(for trimmed: String) -> NSRegularExpression? {
        guard !trimmed.isEmpty, trimmed.count <= 400 else { return nil }
        let key = trimmed.lowercased()
        if let cached = cache.value(forKey: key) { return cached }
        let tokens = trimmed
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map {
                NSRegularExpression.escapedPattern(for: String($0))
                    .replacingOccurrences(of: "'", with: "['’‘]").replacingOccurrences(of: "\"", with: "[\"“”]")
            }
        guard !tokens.isEmpty,
              let compiled = try? NSRegularExpression(pattern: tokens.joined(separator: "\\s+"), options: [.caseInsensitive])
        else { return nil }
        return cache.getOrInsert(key) { compiled }
    }
}

private struct SourceVisualHighlight: Equatable {
    let range: NSRange
    let isPrimary: Bool
}

fileprivate final class SourceNSTextView: NSTextView {
    private struct GeometryKey: Equatable {
        let docGen: Int
        let version: UInt64
        let width: Int
        let ox: Int
        let oy: Int
        let gutter: Bool
        let appearance: NSAppearance.Name
    }

    weak var coordinator: SourceTextSurface.Coordinator?
    var documentGeneration = 0 { didSet { if oldValue != documentGeneration { invalidateHighlightGeometryCache() } } }
    var hasHangingGutter = false { didSet { if oldValue != hasHangingGutter { invalidateHighlightGeometryCache() } } }
    var blockHighlights: [SourceVisualHighlight] = [] { didSet { bumpHighlightsIfChanged(oldValue != blockHighlights) } }
    var inlineHighlights: [SourceVisualHighlight] = [] { didSet { bumpHighlightsIfChanged(oldValue != inlineHighlights) } }

    private var highlightVersion: UInt64 = 0
    private var cachedGeometryKey: GeometryKey?
    private var cachedBlocks: [(rect: NSRect, path: NSBezierPath, color: NSColor)] = []
    private var cachedInlines: [(rect: NSRect, color: NSColor)] = []
    private var contextMenuCharIndex = 0

    private func bumpHighlightsIfChanged(_ changed: Bool) {
        guard changed else { return }
        highlightVersion &+= 1
        invalidateHighlightGeometryCache()
    }

    func configureDefaults(topContentInset: CGFloat) {
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        isEditable = false
        isSelectable = true
        isRichText = true
        allowsUndo = false
        usesFindPanel = true
        isAutomaticLinkDetectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        drawsBackground = true
        backgroundColor = DS.Color.nsCanvas
        textContainerInset = NSSize(width: DS.Space.splitInset, height: topContentInset)
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
    }

    func invalidateHighlightGeometryCache() { cachedGeometryKey = nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateHighlightGeometryCache()
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !blockHighlights.isEmpty || !inlineHighlights.isEmpty else { return }
        ensureCachedHighlightGeometry()
        for block in cachedBlocks where block.rect.intersects(rect) {
            block.color.setFill()
            block.path.fill()
        }
        for inline in cachedInlines where inline.rect.intersects(rect) {
            inline.color.setFill()
            inline.rect.fill(using: .sourceOver)
        }
    }

    private func ensureCachedHighlightGeometry() {
        guard let textContainer,
              let bounds = GlyphHighlightGeometry.textColumnHorizontalBounds(
                  in: self, hasHangingGutter: hasHangingGutter, gutterWidth: DS.Space.hangingGutter
              )
        else {
            cachedBlocks = []
            cachedInlines = []
            cachedGeometryKey = nil
            return
        }
        let origin = textContainerOrigin
        let key = GeometryKey(
            docGen: documentGeneration, version: highlightVersion,
            width: GlyphHighlightGeometry.quantize(textContainer.containerSize.width),
            ox: GlyphHighlightGeometry.quantize(origin.x), oy: GlyphHighlightGeometry.quantize(origin.y),
            gutter: hasHangingGutter, appearance: effectiveAppearance.name
        )
        guard cachedGeometryKey != key else { return }
        cachedBlocks = blockHighlights.compactMap { visual in
            GlyphHighlightGeometry.blockHighlightRect(
                forCharacterRange: visual.range, in: self, horizontalBounds: bounds,
                topPadding: DS.Space.s1, bottomPadding: DS.Space.s1, fallbackFont: DS.Font.nsReading
            ).map { ($0, NSBezierPath(roundedRect: $0, xRadius: DS.Radius.r8, yRadius: DS.Radius.r8), DS.Color.nsAccentTint) }
        }
        cachedInlines = inlineHighlights.flatMap { visual in
            let color = visual.isPrimary ? DS.Color.nsFillSelected : DS.Color.nsFillHover
            return GlyphHighlightGeometry.lineHighlightRects(
                forCharacterRange: visual.range, in: self, horizontalBounds: bounds, fallbackFont: DS.Font.nsReading
            ).map { ($0, color) }
        }
        cachedGeometryKey = key
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func cancelOperation(_ sender: Any?) {
        guard selectedRange().length > 0 else {
            super.cancelOperation(sender)
            return
        }
        setSelectedRange(NSRange(location: 0, length: 0))
        coordinator?.didFinishSelection(in: self)
    }

    override func mouseDown(with event: NSEvent) {
        let startPoint = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)
        let endPoint = convert(window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow, from: nil)
        if selectedRange().length > 0 || hypot(endPoint.x - startPoint.x, endPoint.y - startPoint.y) >= 4 {
            coordinator?.didFinishSelection(in: self)
        } else {
            let charIdx = characterIndexForInsertion(at: endPoint)
            let clickedLink = textStorage.map {
                charIdx >= 0 && charIdx < $0.length && $0.attribute(.link, at: charIdx, effectiveRange: nil) != nil
            } ?? false
            if !clickedLink { coordinator?.didClickCharacterIndex(charIdx) }
        }
    }

    override func keyUp(with event: NSEvent) {
        super.keyUp(with: event)
        if event.modifierFlags.contains(.shift) { coordinator?.didFinishSelection(in: self) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "s",
           window?.firstResponder === self, selectedRange().length > 0 {
            coordinator?.triggerQuickClip(from: self)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func makeMenuItem(_ title: String, tag: Int, key: String = "", action: Selector? = nil) -> NSMenuItem {
        let item = DSAppKitMenuBuilder.makeItem(
            title: title, action: action ?? #selector(handleContextMenu(_:)), keyEquivalent: key, target: self
        )
        item.tag = tag
        if !key.isEmpty { item.keyEquivalentModifierMask = .command }
        return item
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuCharIndex = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let menu = NSMenu()
        if selectedRange().length > 0 {
            menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "收入", items: [
                makeMenuItem("选中内容", tag: 1, key: "s"), makeMenuItem("所在原句", tag: 2),
            ]))
            menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "复制", items: [
                makeMenuItem("选中内容", tag: 3, key: "c"), makeMenuItem("所在原句", tag: 4),
            ]))
            menu.addItem(makeMenuItem("查词", tag: 5))
            return menu
        }
        if coordinator?.blockText(at: contextMenuCharIndex) != nil {
            menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "复制", items: [makeMenuItem("所在段落", tag: 6)]))
        }
        menu.addItem(makeMenuItem("全选", tag: 0, key: "a", action: #selector(NSText.selectAll(_:))))
        return menu
    }

    @objc private func handleContextMenu(_ sender: NSMenuItem) {
        func paste(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        switch sender.tag {
        case 1: coordinator?.triggerQuickClip(from: self)
        case 2: coordinator?.triggerQuickClip(from: self, wholeSentence: true)
        case 3: copy(sender)
        case 4: if let s = coordinator?.contextSentence(from: self) { paste(s) } else { copy(sender) }
        case 5: coordinator?.lookUpCurrentSelection()
        case 6: if let text = coordinator?.blockText(at: contextMenuCharIndex) { paste(text) }
        default: break
        }
    }
}
