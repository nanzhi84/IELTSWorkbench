import AppKit
import CoreServices
import Foundation
import IELTSData
import SwiftUI

@MainActor
public final class LocalDictionaryPopoverPresenter: NSObject, NSPopoverDelegate {
    public static let shared = LocalDictionaryPopoverPresenter()

    private struct CacheKey: Hashable {
        let term: String
        let accent: ClipSpeechAccent
    }

    private static let lookupQueue = DispatchQueue(label: "ielts.workbench.local-dictionary-popover", qos: .userInitiated)
    private let cache = BoundedValueCache<CacheKey, LocalDictionaryEntry?>(countLimit: 64, registerMemoryPurge: false)
    private var requestGeneration: UInt64 = 0
    private var activePopover: NSPopover?
    private var activePopoverTerm: String?
    private var activePopoverDismissRecorded = false
    private var escapeKeyMonitor: Any?
    public weak var observabilityRecorder: ObservabilityRecorder?

    private var resolvedRecorder: ObservabilityRecorder? {
        observabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
    }

    private override init() {
        super.init()
        let dictionaryCache = self.cache
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler(label: "LocalDictionaryPopover") {
            dictionaryCache.removeAll()
        }
    }

    deinit { WindowKeyDownMonitor.removeMonitorSafely(escapeKeyMonitor) }

    public func clearCache() { cache.removeAll() }

    public func dismiss() {
        requestGeneration &+= 1
        closeActivePopover(reason: "programmatic")
    }

    private func dismiss(reason: String) {
        requestGeneration &+= 1
        closeActivePopover(reason: reason)
    }

    public func present(
        term: String, relativeTo positioningRect: NSRect,
        of positioningView: NSView, preferredEdge: NSRectEdge? = nil
    ) {
        let normalized = LocalDictionaryFormatter.normalizeQuery(term)
        guard !normalized.isEmpty, positioningView.window != nil, !positioningView.isHiddenOrHasHiddenAncestor else { return }

        let accent = WorkbenchPreferencesStore.shared.speechAccent
        let cacheKey = CacheKey(term: normalized.lowercased(), accent: accent)
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        requestGeneration &+= 1
        let generation = requestGeneration

        if let cached = cache.value(for: cacheKey) {
            return finishLookup(
                term: normalized, entry: cached, cacheHit: true, startNs: startNs,
                rect: positioningRect, view: positioningView, edge: preferredEdge
            )
        }

        Task { @MainActor [weak self, weak positioningView] in
            let resolved: LocalDictionaryEntry? = await withCheckedContinuation { cont in
                Self.lookupQueue.async {
                    cont.resume(returning: Self.performOfflineLookup(normalizedTerm: normalized, preferredAccent: accent))
                }
            }
            guard let self, self.requestGeneration == generation,
                  let view = positioningView, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
            self.cache.set(resolved, for: cacheKey)
            self.finishLookup(
                term: normalized, entry: resolved, cacheHit: false, startNs: startNs,
                rect: positioningRect, view: view, edge: preferredEdge
            )
        }
    }

    private func recordLookupEvent(term: String, found: Bool, durationMs: Int? = nil, extra: [String: String]) {
        var meta = extra
        meta["term"] = term
        meta["found"] = found ? "1" : "0"
        resolvedRecorder?.recordUIEvent(
            type: .dictLookup, entityType: "dictionary", entityId: term.lowercased(), durationMs: durationMs,
            meta: meta, surface: "local_dict", controlId: "local_dict_lookup"
        )
    }

    private func recordDismissIfNeeded(reason: String) {
        guard !activePopoverDismissRecorded, let term = activePopoverTerm else { return }
        activePopoverDismissRecorded = true
        resolvedRecorder?.recordClick(
            controlId: "local_dict_dismiss",
            surface: "local_dict",
            eventType: .uiClick,
            entityType: "dictionary",
            entityId: term.lowercased(),
            meta: ["reason": reason, "term": term]
        )
    }

    private func finishLookup(
        term: String, entry: LocalDictionaryEntry?, cacheHit: Bool, startNs: UInt64,
        rect: NSRect, view: NSView, edge: NSRectEdge?
    ) {
        let found = entry != nil
        if let recorder = resolvedRecorder {
            let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let ms = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
            recordLookupEvent(
                term: term, found: found, durationMs: Int(ms.rounded()),
                extra: ["cache_hit": cacheHit ? "1" : "0"]
            )
            recorder.recordInputEvent(
                surface: "local_dict",
                fieldName: "dict_term",
                action: "lookup",
                contentText: term,
                previousText: nil,
                entityType: "dictionary",
                entityId: term.lowercased(),
                trigger: "popover_lookup",
                outcome: found ? "found" : "not_found",
                meta: [
                    "cache_hit": cacheHit ? "1" : "0",
                    "found": found ? "1" : "0",
                    "accent": WorkbenchPreferencesStore.shared.speechAccent.rawValue,
                ]
            )
        }
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        closeActivePopover(reason: "replaced")

        let dictURL = LocalDictionaryFormatter.dictionaryAppURL(for: entry?.headword ?? term)
            ?? LocalDictionaryFormatter.dictionaryAppURL(for: term)
        let hosting = NSHostingController(rootView: LocalDictionaryPopoverView(
            queriedTerm: term, entry: entry,
            onOpenInDictionaryApp: dictURL.map { url in
                { [weak self] in
                    self?.recordLookupEvent(term: term, found: entry != nil, extra: ["opened_dict_app": "1"])
                    self?.dismiss(reason: "open_external")
                    NSWorkspace.shared.open(url)
                }
            }
        ))
        let fitted = hosting.sizeThatFits(in: CGSize(width: 360, height: 420))
        let size = NSSize(width: 360, height: min(420, max(132, fitted.height.isFinite ? ceil(fitted.height) : 220)))
        hosting.preferredContentSize = size

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentSize = size
        popover.contentViewController = hosting
        popover.delegate = self
        activePopover = popover
        activePopoverTerm = term
        activePopoverDismissRecorded = false

        if escapeKeyMonitor == nil {
            escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard Thread.isMainThread else { return event }
                let handled = MainActor.assumeIsolated {
                    guard let self, let popover = self.activePopover, popover.isShown,
                          WorkbenchPreferencesStore.shared.matchesCancel(
                              event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window)
                          )
                    else { return false }
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "local_dict_dismiss",
                        surface: "local_dict",
                        event: event,
                        meta: self.activePopoverTerm.map { ["term": $0] }
                    )
                    self.dismiss(reason: "escape")
                    return true
                }
                return handled ? nil : event
            }
        }
        popover.show(relativeTo: clampedRect(rect, in: view), of: view, preferredEdge: edge ?? (view.isFlipped ? .maxY : .minY))
    }

    private func closeActivePopover(reason: String) {
        removeEscapeMonitor()
        guard let existing = activePopover else { return }
        recordDismissIfNeeded(reason: reason)
        activePopover = nil
        activePopoverTerm = nil
        if existing.isShown { existing.performClose(nil) }
    }

    public func popoverDidClose(_ notification: Notification) {
        if let closed = notification.object as? NSPopover, closed === activePopover {
            recordDismissIfNeeded(reason: "transient_outside_click")
            activePopover = nil
            activePopoverTerm = nil
        }
        removeEscapeMonitor()
    }

    private func removeEscapeMonitor() {
        guard let monitor = escapeKeyMonitor else { return }
        escapeKeyMonitor = nil
        NSEvent.removeMonitor(monitor)
    }

    private nonisolated static func performOfflineLookup(
        normalizedTerm: String, preferredAccent: ClipSpeechAccent
    ) -> LocalDictionaryEntry? {
        for candidate in [normalizedTerm] + LocalDictionaryFormatter.fallbackQueryCandidates(for: normalizedTerm) {
            let cfStr = candidate as CFString
            let len = CFStringGetLength(cfStr)
            guard len > 0,
                  let raw = DCSCopyTextDefinition(nil, cfStr, CFRangeMake(0, len))?.takeRetainedValue() as String? else { continue }
            let trimmed = raw.dsTrimmed
            if !trimmed.isEmpty,
               let parsed = LocalDictionaryFormatter.parse(definition: trimmed, queriedTerm: candidate, preferredAccent: preferredAccent) {
                return parsed
            }
        }
        return nil
    }

    private func clampedRect(_ rawRect: NSRect, in view: NSView) -> NSRect {
        let b = view.bounds
        guard b.width.isFinite, b.height.isFinite, b.width > 0, b.height > 0 else { return NSRect(x: 0, y: 0, width: 1, height: 1) }
        let cx = min(max(rawRect.origin.x.isFinite ? rawRect.origin.x : b.midX, b.minX), max(b.minX, b.maxX - 1))
        let cy = min(max(rawRect.origin.y.isFinite ? rawRect.origin.y : b.midY, b.minY), max(b.minY, b.maxY - 1))
        let cw = min(max((rawRect.width.isFinite && rawRect.width > 0) ? rawRect.width : 1, 1), max(1, b.maxX - cx))
        let ch = min(max((rawRect.height.isFinite && rawRect.height > 0) ? rawRect.height : 1, 1), max(1, b.maxY - cy))
        return NSRect(x: cx, y: cy, width: cw, height: ch)
    }
}

private struct LocalDictionaryPopoverView: View {
    let queriedTerm: String
    let entry: LocalDictionaryEntry?
    let onOpenInDictionaryApp: (() -> Void)?

    private func bodyText(
        _ text: String, color: Color = DS.Color.inkSecondary, lineLimit: Int? = nil, multiline: Bool = false
    ) -> some View {
        Text(text).font(DS.Font.body).foregroundStyle(color)
            .lineSpacing(multiline ? DS.Font.lineSpacingBodyMultiline : 0).lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func rowBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, DS.Space.s4)
    }

    private func sectionsStack(_ sections: [LocalDictionarySection]) -> some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in sectionView(section) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            rowBox {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    Text(entry?.headword ?? queriedTerm).font(DS.Font.title).foregroundStyle(DS.Color.ink)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let pron = entry?.pronunciation?.dsNonEmpty { bodyText(pron, lineLimit: 2) }
                }
            }
            if let entry, !entry.sections.isEmpty {
                ViewThatFits(in: .vertical) {
                    rowBox { VStack(alignment: .leading, spacing: DS.Space.s4) { sectionsStack(entry.sections) } }
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: DS.Space.s4) { sectionsStack(entry.sections) }
                            .padding(.horizontal, DS.Space.s4)
                    }
                    .frame(height: 272)
                }
                .frame(maxHeight: 272)
            } else {
                rowBox {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        Text("本地词典暂无该词条").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        if queriedTerm.split(whereSeparator: \.isWhitespace).count > 3 {
                            Text("建议选中单词或常见短语查词").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        }
                    }
                }
            }
            if let onOpenInDictionaryApp {
                rowBox {
                    DSTextButton("在词典中打开", icon: .book2, muted: true, flushRail: .leading, action: onOpenInDictionaryApp)
                        .obsControlId("local_dict_open_external")
                }
            }
        }
        .padding(.top, DS.Space.s4).padding(.bottom, onOpenInDictionaryApp != nil ? DS.Space.s2 : DS.Space.s4)
        .frame(width: 360, alignment: .leading)
        .obsScreen("local_dict")
        .obsEntityContext(["term": queriedTerm])
    }

    private func sectionView(_ section: LocalDictionarySection) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            if section.label != nil || section.pronunciation != nil || section.grammarNote != nil {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        if let label = section.label?.dsNonEmpty { DSChip(label, tone: section.isPromotedMatch ? .accent : .muted) }
                        if let pron = section.pronunciation?.dsNonEmpty { bodyText(pron) }
                    }
                    if let grammar = section.grammarNote?.dsNonEmpty { bodyText(grammar) }
                }
            }
            ForEach(Array(section.senses.enumerated()), id: \.offset) { _, sense in
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    if !sense.definition.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            if let marker = sense.marker?.dsNonEmpty {
                                Text(marker).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary).fixedSize()
                            }
                            bodyText(sense.definition, color: DS.Color.ink, multiline: true)
                        }
                    }
                    ForEach(Array(sense.examples.enumerated()), id: \.offset) { _, example in
                        HangingIconRow(icon: nil, gutter: DS.Space.s6) { bodyText(example, multiline: true) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
