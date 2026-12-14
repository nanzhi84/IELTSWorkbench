import AppKit
import IELTSData
import SwiftUI

struct SourceTextBlock: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var label: String? = nil
    var speaker: String? = nil
    let text: String
    var timestampSec: Double? = nil
}

struct SourceTextHighlightState: Equatable, Sendable {
    var activeBlockId: String? = nil
    var evidenceQuote: String? = nil
    var secondaryQuotes: [String] = []
    var paraphraseSources: [String] = []
    var clippedTexts: [String] = []
}

typealias SourceTextSelection = ReviewClipSelectionPayload

struct SourceTextScrollRequest: Equatable, Sendable {
    var token = UUID()
    let blockId: String
    var quote: String? = nil
}

@MainActor
final class SourceTextSurfaceActionBox {
    var onTapTimestamp: ((Double) -> Void)?
    var onSelectionChanged: ((SourceTextSelection?) -> Void)?
    var onQuickClipShortcut: ((SourceTextSelection) -> Void)?
    var onTapBlock: ((String) -> Void)?

    func update(
        onTapTimestamp: ((Double) -> Void)? = nil,
        onSelectionChanged: ((SourceTextSelection?) -> Void)? = nil,
        onQuickClipShortcut: ((SourceTextSelection) -> Void)? = nil,
        onTapBlock: ((String) -> Void)? = nil
    ) {
        self.onTapTimestamp = onTapTimestamp
        self.onSelectionChanged = onSelectionChanged
        self.onQuickClipShortcut = onQuickClipShortcut
        self.onTapBlock = onTapBlock
    }

    func clear() {
        onTapTimestamp = nil
        onSelectionChanged = nil
        onQuickClipShortcut = nil
        onTapBlock = nil
    }
}

@MainActor
final class SourceTextSurfaceController: ObservableObject {
    let actions = SourceTextSurfaceActionBox()
    fileprivate weak var coordinator: SourceTextSurface.Coordinator?
    fileprivate var latestPlaybackBlockId: String?

    func clearSelection() { coordinator?.clearSelection() }
    func lookUpCurrentSelection(fallbackText: String? = nil) { coordinator?.lookUpCurrentSelection(fallbackText: fallbackText) }
    func resumePlaybackAutoScroll() { coordinator?.resumePlaybackAutoScroll() }

    func setPlaybackBlockId(_ blockId: String?) {
        latestPlaybackBlockId = blockId
        coordinator?.setImperativePlaybackBlockId(blockId)
    }

    func updateActions(
        onTapTimestamp: ((Double) -> Void)? = nil,
        onSelectionChanged: ((SourceTextSelection?) -> Void)? = nil,
        onQuickClipShortcut: ((SourceTextSelection) -> Void)? = nil,
        onTapBlock: ((String) -> Void)? = nil
    ) {
        actions.update(
            onTapTimestamp: onTapTimestamp,
            onSelectionChanged: onSelectionChanged,
            onQuickClipShortcut: onQuickClipShortcut,
            onTapBlock: onTapBlock
        )
    }

    func clearActions() { actions.clear() }
}

struct SourceTextSurface: NSViewRepresentable, Equatable {
    var title: String? = nil
    let blocks: [SourceTextBlock]
    var highlightState = SourceTextHighlightState()
    var scrollRequest: SourceTextScrollRequest? = nil
    var controller: SourceTextSurfaceController? = nil
    var actionBox: SourceTextSurfaceActionBox? = nil
    var topContentInset: CGFloat = DS.Space.splitInset

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.blocks == rhs.blocks && lhs.highlightState == rhs.highlightState
            && lhs.scrollRequest == rhs.scrollRequest && lhs.controller === rhs.controller
            && lhs.actionBox === rhs.actionBox && lhs.topContentInset == rhs.topContentInset
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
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
        textView.obsSurface = context.environment.obsScreen.dsNonEmpty ?? "review.source_text"
        textView.obsEntityContext = context.environment.obsEntityContext
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        scrollView.documentView = textView
        context.coordinator.attach(scrollView: scrollView, textView: textView)
        bindController(context.coordinator)
        context.coordinator.sync(with: self, isInitial: true)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        bindController(context.coordinator)
        context.coordinator.updateObservability(
            surface: context.environment.obsScreen.dsNonEmpty ?? "review.source_text",
            entityContext: context.environment.obsEntityContext
        )
        context.coordinator.sync(with: self, isInitial: false)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown(scrollView: nsView)
    }

    private func bindController(_ coordinator: Coordinator) {
        guard let controller, controller.coordinator !== coordinator else { return }
        controller.coordinator = coordinator
        coordinator.seedImperativePlaybackBlockId(controller.latestPlaybackBlockId)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private var parent: SourceTextSurface
        private var actions: SourceTextSurfaceActionBox? { parent.actionBox ?? parent.controller?.actions }
        private weak var scrollView: NSScrollView?
        private weak var textView: SourceNSTextView?
        private var renderedTitle: String?
        private var renderedTopInset: CGFloat = DS.Space.splitInset
        private var renderedBlocks: [SourceTextBlock] = []
        private var appliedHighlightState = SourceTextHighlightState()
        private var appliedPlaybackBlockId: String?
        private var imperativePlaybackBlockId: String?
        private var lastHandledScrollToken: UUID?
        private var blockRecords: [BlockRangeRecord] = []
        private var blockIndexById: [String: Int] = [:]
        private var appliedDecoratedRanges: [NSRange] = []
        private var clippedCache: (gen: Int, matcher: ClippedTextMatcher, ranges: [NSRange])?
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

        private func removeScrollObserver() {
            if let observer = liveScrollObserver {
                NotificationCenter.default.removeObserver(observer)
                liveScrollObserver = nil
            }
        }

        private func record(forBlockId blockId: String?) -> BlockRangeRecord? {
            blockId.flatMap { blockIndexById[$0] }.map { blockRecords[$0] }
        }

        private func isValid(_ range: NSRange, inLength length: Int) -> Bool {
            GlyphHighlightGeometry.isValidRange(range, inLength: length)
        }

        private static func docRange(_ local: NSRange, in record: BlockRangeRecord) -> NSRange {
            NSRange(location: record.textRange.location + local.location, length: local.length)
        }

        private func resetDocumentCaches() {
            blockRecords = []
            blockIndexById = [:]
            appliedDecoratedRanges = []
            clippedCache = nil
        }

        fileprivate func teardown(scrollView: NSScrollView) {
            documentGeneration &+= 1
            activeProgrammaticScrolls = 0
            removeScrollObserver()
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
            if parent.controller?.coordinator === self {
                parent.controller?.coordinator = nil
                parent.controller?.clearActions()
            }
            textView = nil
            self.scrollView = nil
        }

        fileprivate func seedImperativePlaybackBlockId(_ blockId: String?) { imperativePlaybackBlockId = blockId }

        fileprivate func updateObservability(surface: String, entityContext: [String: String]) {
            textView?.obsSurface = surface
            textView?.obsEntityContext = entityContext
        }

        fileprivate func setImperativePlaybackBlockId(_ blockId: String?) {
            guard imperativePlaybackBlockId != blockId else { return }
            imperativePlaybackBlockId = blockId
            guard appliedPlaybackBlockId != blockId else { return }
            applyHighlights(targetState: parent.highlightState, playbackBlockId: blockId, forceFullReapply: false)
            if let blockId, !blockId.isEmpty { autoFollowPlaybackBlockIfPermitted(blockId) }
        }

        fileprivate func attach(scrollView: NSScrollView, textView: SourceNSTextView) {
            self.scrollView = scrollView
            self.textView = textView
            removeScrollObserver()
            liveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.activeProgrammaticScrolls == 0 else { return }
                    self.lastManualScrollDate = Date()
                    self.actions?.onSelectionChanged?(nil)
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
            let nextHighlight = newParent.highlightState
            let scrollTokenChanged = newParent.scrollRequest != nil && newParent.scrollRequest?.token != lastHandledScrollToken
            parent = newParent

            if contentChanged {
                rebuildDocument()
                applyHighlights(targetState: nextHighlight, playbackBlockId: imperativePlaybackBlockId, forceFullReapply: true)
            } else if previousHighlight != nextHighlight || appliedPlaybackBlockId != imperativePlaybackBlockId {
                applyHighlights(targetState: nextHighlight, playbackBlockId: imperativePlaybackBlockId, forceFullReapply: false)
            }

            if scrollTokenChanged, let req = newParent.scrollRequest {
                lastHandledScrollToken = req.token
                scrollToTarget(blockId: req.blockId, quote: req.quote, animated: !isInitial)
            } else if let activeId = nextHighlight.activeBlockId, !activeId.isEmpty {
                if isInitial || contentChanged {
                    let gen = documentGeneration
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.documentGeneration == gen else { return }
                        self.scrollToTarget(blockId: activeId, quote: nextHighlight.evidenceQuote, animated: false)
                    }
                } else if previousHighlight.activeBlockId != nextHighlight.activeBlockId
                            || previousHighlight.evidenceQuote != nextHighlight.evidenceQuote {
                    scrollToTarget(blockId: activeId, quote: nextHighlight.evidenceQuote, animated: true)
                }
            } else if contentChanged {
                scrollToTop()
            }
        }

        func clearSelection() {
            guard let textView else { return }
            if textView.selectedRange().length > 0 { textView.setSelectedRange(NSRange(location: 0, length: 0)) }
            if textView.window?.firstResponder === textView { textView.window?.makeFirstResponder(nil) }
            actions?.onSelectionChanged?(nil)
        }

        func lookUpCurrentSelection(fallbackText: String? = nil) {
            guard let textView, let anchor = GlyphHighlightGeometry.selectionLookupAnchor(
                in: textView, fallbackText: fallbackText, requireVisibleRect: false
            ) else { return }
            LocalDictionaryPopoverPresenter.shared.present(term: anchor.term, relativeTo: anchor.rect, of: textView)
        }

        func resumePlaybackAutoScroll() {
            lastManualScrollDate = .distantPast
            if let playbackId = appliedPlaybackBlockId, !playbackId.isEmpty {
                scrollToTarget(blockId: playbackId, quote: nil, animated: true)
            }
        }

        func scrollToTarget(blockId: String, quote: String?, animated: Bool) {
            guard let textView, let scrollView, let record = record(forBlockId: blockId) else { return }
            let targetRange = quote?.dsNonEmpty.flatMap { Self.findSubstringRange($0, inside: record) } ?? record.fullRange
            guard let rect = GlyphHighlightGeometry.boundingRect(forCharacterRange: targetRange, in: textView) else { return }
            let clipView = scrollView.contentView
            let visibleH = clipView.bounds.height
            let docH = max(textView.frame.height, rect.maxY + textView.textContainerInset.height * 2)
            guard visibleH.isFinite, visibleH > 0, docH.isFinite, rect.minY.isFinite else { return }
            let desiredY = min(max(0, rect.minY - visibleH * 0.30), max(0, docH - visibleH))
            guard desiredY.isFinite else { return }

            let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            activeProgrammaticScrolls += 1
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.24
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: desiredY))
                }, completionHandler: { [weak self, weak scrollView, weak clipView] in
                    Task { @MainActor [weak self, weak scrollView, weak clipView] in
                        self?.finishProgrammaticScroll(scrollView: scrollView, clipView: clipView)
                    }
                })
            } else {
                clipView.scroll(to: NSPoint(x: 0, y: desiredY))
                finishProgrammaticScroll(scrollView: scrollView, clipView: clipView)
            }
        }

        private func scrollToTop() {
            guard let scrollView else { return }
            let clipView = scrollView.contentView
            guard clipView.bounds.origin.y > 0.5 else { return }
            activeProgrammaticScrolls += 1
            clipView.scroll(to: .zero)
            finishProgrammaticScroll(scrollView: scrollView, clipView: clipView)
        }

        private func finishProgrammaticScroll(scrollView: NSScrollView?, clipView: NSClipView?) {
            if let scrollView, let clipView { scrollView.reflectScrolledClipView(clipView) }
            activeProgrammaticScrolls = max(0, activeProgrammaticScrolls - 1)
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

            if let rawTitle = parent.title?.dsNonEmpty {
                let titlePara = NSMutableParagraphStyle()
                titlePara.lineSpacing = DS.Font.lineSpacingTitle
                titlePara.paragraphSpacing = DS.Space.s6
                append(rawTitle + "\n", font: DS.Font.nsTitle, color: DS.Color.nsInk, para: titlePara)
            }

            let timestampFont = DS.Font.nsBody(tabular: true)
            let gutterWidth = DS.Space.hangingGutter
            let hasAnyGutter = parent.blocks.contains { $0.label?.dsNonEmpty != nil }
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
                let trimmedLabel = hasAnyGutter ? block.label?.dsNonEmpty : nil
                let para = styles[(isLast ? 2 : 0) + (trimmedLabel != nil ? 0 : 1)]

                var labelRange: NSRange?
                if let trimmedLabel {
                    let labelStart = document.length
                    let link = block.timestampSec.flatMap { _ -> URL? in
                        let enc = block.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? block.id
                        return URL(string: "\(Self.timestampLinkScheme)://block?id=\(enc)")
                    }
                    append(
                        trimmedLabel, font: link != nil ? timestampFont : DS.Font.nsBodyStrong,
                        color: DS.Color.nsInkSecondary, para: para, link: link
                    )
                    labelRange = NSRange(location: labelStart, length: document.length - labelStart)
                    append("\t", font: DS.Font.nsReading, para: para)
                }

                let contentStart = document.length
                if let speaker = block.speaker?.dsNonEmpty {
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

        private func applyHighlights(
            targetState next: SourceTextHighlightState, playbackBlockId nextPlayback: String?, forceFullReapply: Bool
        ) {
            guard let textView, let textStorage = textView.textStorage else { return }
            let previous = appliedHighlightState
            let previousPlayback = appliedPlaybackBlockId
            appliedHighlightState = next
            appliedPlaybackBlockId = nextPlayback
            let savedSelection = textView.selectedRange()
            let docLength = textStorage.length

            let onlyPlaybackChanged = !forceFullReapply && previous == next && previousPlayback != nextPlayback

            textStorage.beginEditing()
            let labelIds = onlyPlaybackChanged
                ? [previousPlayback, nextPlayback] : [previous.activeBlockId, previousPlayback, next.activeBlockId, nextPlayback]
            for id in labelIds { updateLabelTint(forBlockId: id, in: textStorage) }
            if !onlyPlaybackChanged {
                for range in appliedDecoratedRanges where isValid(range, inLength: docLength) {
                    textStorage.removeAttribute(.backgroundColor, range: range)
                    DS.TextMark.clearUnderlineAttributes(in: textStorage, range: range)
                }
                appliedDecoratedRanges.removeAll(keepingCapacity: true)

                func decorate(_ ranges: [NSRange], with attrs: [NSAttributedString.Key: Any]) {
                    for r in ranges where isValid(r, inLength: docLength) {
                        textStorage.addAttributes(attrs, range: r)
                        appliedDecoratedRanges.append(r)
                    }
                }
                let paraphraseRanges = next.paraphraseSources.compactMap {
                    findBestSubstringRange($0, preferredBlockId: next.activeBlockId)
                }
                decorate(paraphraseRanges, with: DS.TextMark.paraphrase(active: false).nsAttributes())
                decorate(resolvedClippedRanges(for: next.clippedTexts), with: DS.TextMark.saved.nsAttributes())

                let inlineQueries = next.secondaryQuotes.map { ($0, false) } + (next.evidenceQuote.map { [($0, true)] } ?? [])
                let inlineVisuals: [SourceVisualHighlight] = inlineQueries.compactMap { query, primary in
                    guard let range = findBestSubstringRange(query, preferredBlockId: next.activeBlockId),
                          isValid(range, inLength: docLength) else { return nil }
                    return .init(range: range, isPrimary: primary)
                }
                if textView.inlineHighlights != inlineVisuals { textView.inlineHighlights = inlineVisuals }
            }
            textStorage.endEditing()

            let blockRanges: [NSRange] = [next.activeBlockId, nextPlayback != next.activeBlockId ? nextPlayback : nil].compactMap { id in
                guard let range = record(forBlockId: id)?.contentRange,
                      isValid(range, inLength: docLength), range.length > 0 else { return nil }
                return range
            }
            if textView.blockHighlights != blockRanges { textView.blockHighlights = blockRanges }
            textView.setNeedsDisplay(textView.visibleRect)

            if isValid(savedSelection, inLength: textStorage.length), textView.selectedRange() != savedSelection {
                textView.setSelectedRange(savedSelection)
            }
        }

        private func updateLabelTint(forBlockId blockId: String?, in textStorage: NSTextStorage) {
            guard let blockId, let labelRange = record(forBlockId: blockId)?.labelRange,
                  isValid(labelRange, inLength: textStorage.length)
            else { return }
            let isActive = blockId == appliedHighlightState.activeBlockId || blockId == appliedPlaybackBlockId
            textStorage.addAttribute(.foregroundColor, value: isActive ? DS.Color.nsAccent : DS.Color.nsInkSecondary, range: labelRange)
        }

        private func autoFollowPlaybackBlockIfPermitted(_ blockId: String) {
            guard Date().timeIntervalSince(lastManualScrollDate) >= 3.0, let textView, let scrollView,
                  let record = record(forBlockId: blockId),
                  let rect = GlyphHighlightGeometry.boundingRect(forCharacterRange: record.fullRange, in: textView)
            else { return }
            let visible = scrollView.contentView.bounds
            if rect.minY < visible.minY + visible.height * 0.18 || rect.maxY > visible.minY + visible.height * 0.75 {
                scrollToTarget(blockId: blockId, quote: nil, animated: true)
            }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == Self.timestampLinkScheme else { return false }
            let queryId = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "id" })?.value?.dsNonEmpty
            guard let blockId = queryId ?? url.host?.removingPercentEncoding,
                  let sec = record(forBlockId: blockId)?.timestampSec
            else { return false }
            actions?.onTapTimestamp?(sec)
            return true
        }

        fileprivate func didFinishSelection(in textView: SourceNSTextView) {
            actions?.onSelectionChanged?(buildCurrentSelection(from: textView))
        }
        fileprivate func blockText(at charIndex: Int) -> String? { recordContaining(charIndex: charIndex)?.text.dsNonEmpty }
        fileprivate func contextSentence(from textView: SourceNSTextView) -> String? {
            buildCurrentSelection(from: textView)?.contextSentence.dsNonEmpty
        }

        fileprivate func didClickCharacterIndex(_ charIndex: Int) {
            actions?.onSelectionChanged?(nil)
            if let record = recordContaining(charIndex: charIndex) { actions?.onTapBlock?(record.blockId) }
        }

        fileprivate func triggerQuickClip(from textView: SourceNSTextView, wholeSentence: Bool = false) {
            guard let sel = buildCurrentSelection(from: textView) else { return }
            if wholeSentence {
                guard let sentence = sel.contextSentence.dsNonEmpty else { return }
                actions?.onQuickClipShortcut?(SourceTextSelection(
                    selectedText: sentence, contextSentence: sentence, highlightStart: 0, highlightEnd: sentence.count,
                    blockId: sel.blockId, anchorRect: sel.anchorRect
                ))
            } else {
                actions?.onQuickClipShortcut?(sel)
            }
        }

        private func buildCurrentSelection(from textView: NSTextView) -> SourceTextSelection? {
            guard let scrollView else { return nil }
            let selRange = textView.selectedRange()
            let nsString = textView.string as NSString
            guard selRange.length > 0, isValid(selRange, inLength: nsString.length),
                  let trimmedSelected = ReviewSentenceExtractor.normalizeSpaces(nsString.substring(with: selRange)).dsNonEmpty
            else { return nil }

            let trimmedRange = GlyphHighlightGeometry.trimmedWhitespaceRange(selRange, in: nsString) ?? selRange
            let blockRecord = recordContaining(charIndex: trimmedRange.location)
            let res: ReviewSentenceExtractor.Result = if let record = blockRecord, trimmedRange.length > 0,
               trimmedRange.location >= record.textRange.location, NSMaxRange(trimmedRange) <= NSMaxRange(record.textRange) {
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

        private func resolvedClippedRanges(for clippedTexts: [String]) -> [NSRange] {
            let matcher = ClippedTextMatcher.shared(for: clippedTexts)
            if let cached = clippedCache, cached.gen == documentGeneration, cached.matcher === matcher { return cached.ranges }
            let computed = matcher.isEmpty ? [] : matcher.entries.flatMap { findAllClippedRanges(for: $0, matcher: matcher, maxMatches: 3) }
            clippedCache = (documentGeneration, matcher, computed)
            return computed
        }

        private func recordContaining(charIndex: Int) -> BlockRangeRecord? {
            let idx = blockRecords.partitionPoint { $0.fullRange.location + $0.fullRange.length >= charIndex }
            return (idx < blockRecords.count && charIndex >= blockRecords[idx].fullRange.location) ? blockRecords[idx] : nil
        }

        private func findBestSubstringRange(_ query: String, preferredBlockId: String?) -> NSRange? {
            guard let trimmed = query.dsNonEmpty else { return nil }
            if let preferred = record(forBlockId: preferredBlockId),
               let hit = Self.findSubstringRange(trimmed, inside: preferred) { return hit }
            return blockRecords.lazy.compactMap { Self.findSubstringRange(trimmed, inside: $0) }.first
        }

        private static func matchesWordBoundaries(
            _ range: Range<String.Index>, in haystack: String, entry: ClippedTextMatcher.CompiledNeedle
        ) -> Bool {
            ReviewTextSpanSearch.isWordBoundarySafe(
                range, in: haystack, checkLeading: entry.checkLeading, checkTrailing: entry.checkTrailing, allowUnderscore: true
            )
        }

        private func findAllClippedRanges(
            for entry: ClippedTextMatcher.CompiledNeedle, matcher: ClippedTextMatcher, maxMatches: Int
        ) -> [NSRange] {
            guard maxMatches > 0 else { return [] }
            var hits: [NSRange] = []
            var localMatches: [NSRange] = []
            localMatches.reserveCapacity(maxMatches)
            for record in blockRecords where hits.count < maxMatches {
                localMatches.removeAll(keepingCapacity: true)
                matcher.appendMatches(for: entry, in: record.preparedHaystack, maxMatches: maxMatches - hits.count, into: &localMatches)
                if !localMatches.isEmpty {
                    hits.append(contentsOf: localMatches.map { Self.docRange($0, in: record) })
                } else if entry.hasWhitespace, let regex = SourceTextRegexCache.flexibleWhitespaceRegex(for: entry.rawTrimmed) {
                    let haystack = record.text
                    for match in regex.matches(in: haystack, range: NSRange(haystack.startIndex..., in: haystack))
                        where hits.count < maxMatches {
                        if match.range.location != NSNotFound, let range = Range(match.range, in: haystack),
                           Self.matchesWordBoundaries(range, in: haystack, entry: entry) {
                            hits.append(Self.docRange(match.range, in: record))
                        }
                    }
                }
            }
            return hits
        }

        private static func findSubstringRange(_ trimmed: String, inside record: BlockRangeRecord) -> NSRange? {
            let haystack = record.text
            guard !trimmed.isEmpty, !haystack.isEmpty else { return nil }
            if let range = haystack.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) {
                return docRange(NSRange(range, in: haystack), in: record)
            }
            guard let regex = SourceTextRegexCache.flexibleWhitespaceRegex(for: trimmed),
                  let match = regex.firstMatch(in: haystack, range: NSRange(haystack.startIndex..., in: haystack)),
                  match.range.location != NSNotFound
            else { return nil }
            return docRange(match.range, in: record)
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

private enum SourceTextRegexCache {
    private static let cache = BoundedValueCache<String, NSRegularExpression?>(countLimit: 128)

    static func flexibleWhitespaceRegex(for trimmed: String) -> NSRegularExpression? {
        guard !trimmed.isEmpty, trimmed.count <= 400 else { return nil }
        return cache.getOrInsert(trimmed.lowercased()) {
            let tokens = trimmed
                .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
                .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
                .map {
                    NSRegularExpression.escapedPattern(for: String($0))
                        .replacingOccurrences(of: "'", with: "['’‘]").replacingOccurrences(of: "\"", with: "[\"“”]")
                }
            return tokens.isEmpty ? nil : try? NSRegularExpression(pattern: tokens.joined(separator: "\\s+"), options: [.caseInsensitive])
        }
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
    var obsSurface: String = "review.source_text"
    var obsEntityContext: [String: String] = [:]
    var documentGeneration = 0 { didSet { if oldValue != documentGeneration { invalidateHighlightGeometryCache() } } }
    var hasHangingGutter = false { didSet { if oldValue != hasHangingGutter { invalidateHighlightGeometryCache() } } }
    var blockHighlights: [NSRange] = [] { didSet { bumpHighlightsIfChanged(oldValue != blockHighlights) } }
    var inlineHighlights: [SourceVisualHighlight] = [] { didSet { bumpHighlightsIfChanged(oldValue != inlineHighlights) } }

    private var highlightVersion: UInt64 = 0
    private var cachedGeometryKey: GeometryKey?
    private var cachedBlocks: [(rect: NSRect, path: NSBezierPath)] = []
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
        if !cachedBlocks.isEmpty {
            DS.Color.nsAccentTint.setFill()
            for block in cachedBlocks where block.rect.intersects(rect) { block.path.fill() }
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
        cachedBlocks = blockHighlights.compactMap { range in
            GlyphHighlightGeometry.blockHighlightRect(
                forCharacterRange: range, in: self, horizontalBounds: bounds,
                topPadding: DS.Space.s1, bottomPadding: DS.Space.s1, fallbackFont: DS.Font.nsReading
            ).map { ($0, NSBezierPath(roundedRect: $0, xRadius: DS.Radius.r8, yRadius: DS.Radius.r8)) }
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
        WindowKeyDownMonitor.recordHandledShortcut(
            actionId: "source_text_clear_selection",
            surface: obsSurface,
            keyCombo: "esc",
            meta: obsEntityContext.isEmpty ? nil : obsEntityContext
        )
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
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "source_text_quick_clip",
                surface: obsSurface,
                event: event,
                meta: obsEntityContext.isEmpty ? nil : obsEntityContext
            )
            coordinator?.triggerQuickClip(from: self)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func makeMenuItem(_ title: String, tag: Int, itemId: String, key: String = "", action: Selector? = nil) -> NSMenuItem {
        let item = DSAppKitMenuBuilder.makeItem(
            title: title, action: action ?? #selector(handleContextMenu(_:)), keyEquivalent: key, target: self,
            obsSurface: obsSurface, obsMenuId: "source_text_context_menu", obsItemId: itemId,
            obsMeta: obsEntityContext.isEmpty ? nil : obsEntityContext
        )
        item.tag = tag
        if !key.isEmpty { item.keyEquivalentModifierMask = .command }
        return item
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuCharIndex = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let menu = NSMenu()
        let hasSelection = selectedRange().length > 0
        if hasSelection {
            menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "收入", items: [
                makeMenuItem("选中内容", tag: 1, itemId: "source_menu_clip_selection", key: "s"),
                makeMenuItem("所在原句", tag: 2, itemId: "source_menu_clip_sentence"),
            ]))
            menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "复制", items: [
                makeMenuItem("选中内容", tag: 0, itemId: "source_menu_copy_selection", key: "c", action: #selector(NSText.copy(_:))),
                makeMenuItem("所在原句", tag: 4, itemId: "source_menu_copy_sentence"),
            ]))
            menu.addItem(makeMenuItem("查词", tag: 5, itemId: "source_menu_lookup"))
        } else {
            if coordinator?.blockText(at: contextMenuCharIndex) != nil {
                menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "复制", items: [
                    makeMenuItem("所在段落", tag: 6, itemId: "source_menu_copy_paragraph"),
                ]))
            }
            menu.addItem(makeMenuItem("全选", tag: 0, itemId: "source_menu_select_all", key: "a", action: #selector(NSText.selectAll(_:))))
        }
        var openMeta = obsEntityContext
        openMeta["has_selection"] = hasSelection ? "1" : "0"
        DSAppKitMenuBuilder.recordMenuOpen(
            menuId: "source_text_context_menu",
            surface: obsSurface,
            itemCount: menu.items.count,
            meta: openMeta
        )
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
        case 4: if let s = coordinator?.contextSentence(from: self) { paste(s) } else { copy(sender) }
        case 5: coordinator?.lookUpCurrentSelection()
        case 6: if let text = coordinator?.blockText(at: contextMenuCharIndex) { paste(text) }
        default: break
        }
    }
}
