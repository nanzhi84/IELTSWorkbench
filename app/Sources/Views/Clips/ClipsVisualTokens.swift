import Foundation
import IELTSData
import SwiftUI

// MARK: - Domain-Scoped Clips Helpers (Zero Cross-Module Extensions on IELTSData/Foundation)

enum ClipsHelpers {
    nonisolated static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func chipTone(for priority: StudyClipPriority) -> DSChip.Tone {
        switch priority {
        case .high: .accent
        case .medium: .neutral
        case .low, .unrated: .muted
        }
    }

    static func headword(for clip: StudyClip, metadata: PreparedClipConsolidationMetadata) -> String {
        let selected = trimmed(metadata.display.selectedText)
        return selected.isEmpty ? trimmed(clip.contextSentence) : selected
    }

    static func speakablePrimaryText(for clip: StudyClip, metadata: PreparedClipConsolidationMetadata) -> String {
        let context = trimmed(clip.contextSentence)
        return (metadata.isFullSentence && !context.isEmpty) ? context : headword(for: clip, metadata: metadata)
    }

    static func updating(
        _ clip: StudyClip, note: String? = nil, isMastered: Bool? = nil,
        masteredAt: String?? = nil, recallStreak: Int? = nil, lastRecalledAt: String?? = nil
    ) -> StudyClip {
        StudyClip(
            id: clip.id, selectedText: clip.selectedText, contextSentence: clip.contextSentence,
            highlightStart: clip.highlightStart, highlightEnd: clip.highlightEnd,
            note: note ?? clip.note, meaning: clip.meaning, priority: clip.priority,
            skill: clip.skill, sourceTest: clip.sourceTest, sourceURL: clip.sourceURL,
            isMastered: isMastered ?? clip.isMastered, masteredAt: masteredAt ?? clip.masteredAt,
            recallStreak: recallStreak ?? clip.recallStreak, lastRecalledAt: lastRecalledAt ?? clip.lastRecalledAt,
            createdAt: clip.createdAt, updatedAt: clip.updatedAt
        )
    }
}

/// Non-publishing box so parent views retain an `ObservableObject` without subscribing to its ticks.
@MainActor
final class ClipUnobservedBox<Value>: ObservableObject {
    let value: Value
    init(_ value: Value) { self.value = value }
}

struct ClipItemActions {
    let onUpdatePriority: (StudyClip, StudyClipPriority) -> Void
    let onMarkMastered: (StudyClip) -> Void
    let onResetProgress: (StudyClip) -> Void
    let onRequestDelete: (StudyClip) -> Void
}

// MARK: - Shared Bounded LRU Cache & Serialized Background SQLite Queue

final class BoundedClipCache<Key: Hashable, Value>: @unchecked Sendable {
    private let maxEntries: Int
    private let lock = NSLock()
    private var storage: [Key: (value: Value, lastAccess: UInt64)] = [:]
    private var clock: UInt64 = 0

    init(maxEntries: Int, registerPurge: Bool = true) {
        self.maxEntries = max(1, maxEntries)
        if registerPurge { ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.clear() } }
    }

    func clear() { lock.withLock { storage.removeAll(keepingCapacity: false) } }

    func get(_ key: Key) -> Value? {
        lock.withLock {
            guard var entry = storage[key] else { return nil }
            clock &+= 1
            entry.lastAccess = clock
            storage[key] = entry
            return entry.value
        }
    }

    func set(_ value: Value, for key: Key) {
        lock.withLock {
            if storage[key] == nil, storage.count >= maxEntries {
                for pair in storage.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }).prefix(max(1, maxEntries / 4)) {
                    storage.removeValue(forKey: pair.key)
                }
            }
            clock &+= 1
            storage[key] = (value, clock)
        }
    }
}

struct ClipUncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Serialized FIFO background queue for all `study_clips` SQLite mutations and write-ordered reloads.
final class ClipAsyncWriteQueue: @unchecked Sendable {
    static let shared = ClipAsyncWriteQueue()
    private let queue = DispatchQueue(label: "ielts.workbench.clips.db-writes", qos: .userInitiated)
    private init() {}

    func enqueue<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }

    func enqueueDetached<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T,
        onComplete: (@MainActor @Sendable (Result<T, Error>) -> Void)? = nil
    ) {
        queue.async {
            let result = Result { try operation() }
            if let onComplete { Task { @MainActor in onComplete(result) } }
        }
    }
}

// MARK: - Unified Context Sentence Highlighter with Bounded O(1) Cache (§1.1 & §4.5)

enum ClipContextHighlighter {
    private struct CacheKey: Hashable {
        let clipId: Int64
        let contextSentence: String
        let selectedText: String
        let highlightStart: Int
        let highlightEnd: Int
        let isDarkMode: Bool
    }

    private static let cache = BoundedClipCache<CacheKey, AttributedString>(maxEntries: 64)

    static func highlightedSentence(
        for clip: StudyClip, colorScheme: ColorScheme = .light, metadata: PreparedClipConsolidationMetadata? = nil
    ) -> AttributedString {
        let key = CacheKey(
            clipId: clip.id, contextSentence: clip.contextSentence, selectedText: clip.selectedText,
            highlightStart: clip.highlightStart, highlightEnd: clip.highlightEnd, isDarkMode: colorScheme == .dark
        )
        if let cached = cache.get(key) { return cached }
        let display = metadata?.display ?? clip.resolvedDisplaySelection
        let sentence = clip.contextSentence
        var attributed = AttributedString(sentence)
        attributed.font = DS.Font.reading
        attributed.foregroundColor = DS.Color.ink
        if display.highlightStart >= 0, display.highlightEnd > display.highlightStart, display.highlightEnd <= sentence.count {
            let sIdx = sentence.index(sentence.startIndex, offsetBy: display.highlightStart)
            let eIdx = sentence.index(sentence.startIndex, offsetBy: display.highlightEnd)
            if let aStart = AttributedString.Index(sIdx, within: attributed),
               let aEnd = AttributedString.Index(eIdx, within: attributed)
            {
                attributed[aStart..<aEnd].font = DS.Font.readingStrong
                attributed[aStart..<aEnd].foregroundColor = DS.Color.ink
                DS.TextMark.saved.apply(to: &attributed[aStart..<aEnd])
            }
        }
        cache.set(attributed, for: key)
        return attributed
    }
}
