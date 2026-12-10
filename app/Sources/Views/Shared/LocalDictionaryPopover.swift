import AppKit
import CoreServices
import Foundation
import IELTSData
import SwiftUI

/// Native offline `NSPopover` presenter backed exclusively by `DCSCopyTextDefinition` and `dict://`.
@MainActor
public final class LocalDictionaryPopoverPresenter: NSObject, NSPopoverDelegate {
    public static let shared = LocalDictionaryPopoverPresenter()

    private struct CacheKey: Hashable {
        let term: String
        let accent: ClipSpeechAccent
    }

    private static let lookupQueue = DispatchQueue(label: "ielts.workbench.local-dictionary-popover", qos: .userInitiated)
    private var cache: [CacheKey: (entry: LocalDictionaryEntry?, access: UInt64)] = [:]
    private var accessClock: UInt64 = 0
    private var requestGeneration: UInt64 = 0
    private var activePopover: NSPopover?
    private var escapeKeyMonitor: Any?
    public weak var observabilityRecorder: ObservabilityRecorder?

    private override init() {
        super.init()
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler {
            Task { @MainActor in LocalDictionaryPopoverPresenter.shared.clearCache() }
        }
    }

    deinit { SharedEventMonitorTokenBox.removeSafely(escapeKeyMonitor) }

    public func clearCache() { cache.removeAll(keepingCapacity: false) }

    public func dismiss() {
        requestGeneration &+= 1
        closeActivePopover()
    }

    public func present(
        term: String, relativeTo positioningRect: NSRect,
        of positioningView: NSView, preferredEdge: NSRectEdge? = nil
    ) {
        let normalized = LocalDictionaryFormatter.normalizeQuery(term)
        guard !normalized.isEmpty, positioningView.window != nil, !positioningView.isHiddenOrHasHiddenAncestor else { return }

        let storedAccent = UserDefaults.standard.string(forKey: "ielts.workbench.clips.speechAccent") ?? ""
        let accent = ClipSpeechAccent(rawValue: storedAccent) ?? .british
        let cacheKey = CacheKey(term: normalized.lowercased(), accent: accent)
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        requestGeneration &+= 1
        let generation = requestGeneration

        if let cached = cache[cacheKey] {
            accessClock &+= 1
            cache[cacheKey] = (cached.entry, accessClock)
            return finishLookup(
                term: normalized, entry: cached.entry, cacheHit: true, startNs: startNs,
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
            if self.cache[cacheKey] == nil, self.cache.count >= 64,
               let oldest = self.cache.min(by: { $0.value.access < $1.value.access })?.key {
                self.cache.removeValue(forKey: oldest)
            }
            self.accessClock &+= 1
            self.cache[cacheKey] = (resolved, self.accessClock)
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
        observabilityRecorder?.recordUIEvent(
            type: .dictLookup, entityType: "dictionary", entityId: term.lowercased(), durationMs: durationMs, meta: meta
        )
    }

    private func finishLookup(
        term: String, entry: LocalDictionaryEntry?, cacheHit: Bool, startNs: UInt64,
        rect: NSRect, view: NSView, edge: NSRectEdge?
    ) {
        if observabilityRecorder != nil {
            let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let ms = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
            recordLookupEvent(
                term: term, found: entry != nil, durationMs: Int(ms.rounded()),
                extra: ["cache_hit": cacheHit ? "1" : "0", "lookup_ms": String(format: "%.2f", ms)]
            )
        }
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return }
        closeActivePopover()

        let dictURL = LocalDictionaryFormatter.dictionaryAppURL(for: entry?.headword ?? term)
            ?? LocalDictionaryFormatter.dictionaryAppURL(for: term)
        let hosting = NSHostingController(rootView: LocalDictionaryPopoverView(
            queriedTerm: term, entry: entry,
            onOpenInDictionaryApp: dictURL.map { url in
                { [weak self] in
                    self?.recordLookupEvent(term: term, found: entry != nil, extra: ["opened_dict_app": "1"])
                    self?.dismiss()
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

        if escapeKeyMonitor == nil {
            escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard Thread.isMainThread, event.keyCode == 53 else { return event }
                let handled = MainActor.assumeIsolated {
                    guard let self, let popover = self.activePopover, popover.isShown else { return false }
                    self.dismiss()
                    return true
                }
                return handled ? nil : event
            }
        }
        popover.show(relativeTo: clampedRect(rect, in: view), of: view, preferredEdge: edge ?? (view.isFlipped ? .maxY : .minY))
    }

    private func closeActivePopover() {
        removeEscapeMonitor()
        guard let existing = activePopover else { return }
        activePopover = nil
        if existing.isShown { existing.performClose(nil) }
    }

    public func popoverDidClose(_ notification: Notification) {
        if let closed = notification.object as? NSPopover, closed === activePopover { activePopover = nil }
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
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    if let pron = entry?.pronunciation, !pron.isEmpty { bodyText(pron, lineLimit: 2) }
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
                rowBox { DSTextButton("在词典中打开", icon: .book2, muted: true, flushRail: .leading, action: onOpenInDictionaryApp) }
            }
        }
        .padding(.top, DS.Space.s4).padding(.bottom, onOpenInDictionaryApp != nil ? DS.Space.s2 : DS.Space.s4)
        .frame(width: 360, alignment: .leading)
    }

    private func sectionView(_ section: LocalDictionarySection) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            if section.label != nil || section.pronunciation != nil || section.grammarNote != nil {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        if let label = section.label, !label.isEmpty { DSChip(label, tone: section.isPromotedMatch ? .accent : .muted) }
                        if let pron = section.pronunciation, !pron.isEmpty { bodyText(pron) }
                    }
                    if let grammar = section.grammarNote, !grammar.isEmpty { bodyText(grammar) }
                }
            }
            ForEach(Array(section.senses.enumerated()), id: \.offset) { _, sense in
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    if !sense.definition.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            if let marker = sense.marker, !marker.isEmpty {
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
