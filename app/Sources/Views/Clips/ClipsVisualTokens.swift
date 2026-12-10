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

    static func parseSprintMode(_ raw: String) -> (enter: Bool, autoReveal: Bool) {
        let mode = trimmed(raw).lowercased()
        return (["1", "true", "revealed"].contains(mode), mode == "revealed")
    }

    static func consume(_ action: () -> Void) -> Bool {
        action()
        return true
    }

    static func proseText(
        _ text: String, font: Font = DS.Font.body, color: Color = DS.Color.inkSecondary,
        lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline
    ) -> some View {
        Text(text).font(font).foregroundStyle(color).lineSpacing(lineSpacing)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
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

struct ClipTextKey: Hashable, Sendable {
    let id: Int64
    let selectedText, contextSentence: String
    let highlightStart, highlightEnd: Int
    init(_ c: StudyClip) {
        (id, selectedText, contextSentence, highlightStart, highlightEnd) = (c.id, c.selectedText, c.contextSentence, c.highlightStart, c.highlightEnd)
    }
}

struct ClipItemActions {
    let onUpdatePriority: (StudyClip, StudyClipPriority) -> Void
    let onMarkMastered: (StudyClip) -> Void
    let onResetProgress: (StudyClip) -> Void
    let onRequestDelete: (StudyClip) -> Void
}

// MARK: - Serialized Background SQLite Queue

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
        let clip: ClipTextKey
        let isDarkMode: Bool
    }

    private static let cache = ReviewBoundedCache<CacheKey, AttributedString>(countLimit: 64)

    static func highlightedSentence(
        for clip: StudyClip, colorScheme: ColorScheme = .light, metadata: PreparedClipConsolidationMetadata? = nil
    ) -> AttributedString {
        let key = CacheKey(clip: ClipTextKey(clip), isDarkMode: colorScheme == .dark)
        return cache.getOrInsert(key) {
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
            return attributed
        }
    }
}
