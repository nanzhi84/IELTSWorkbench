import IELTSData
import SwiftUI

enum ClipsHelpers {
    static func chipTone(for priority: StudyClipPriority) -> DSChip.Tone {
        priority == .high ? .accent : (priority == .medium ? .neutral : .muted)
    }

    static func headword(for clip: StudyClip, metadata: PreparedClipConsolidationMetadata) -> String {
        metadata.display.selectedText.dsNonEmpty ?? clip.contextSentence.dsNonEmpty ?? "（空词句）"
    }

    static func hasSpeakableContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    static func speakablePrimaryText(for clip: StudyClip, metadata: PreparedClipConsolidationMetadata) -> String {
        let context = clip.contextSentence.dsTrimmed
        let candidate = (metadata.isFullSentence && !context.isEmpty) ? context : (metadata.display.selectedText.dsNonEmpty ?? context)
        return hasSpeakableContent(candidate) ? candidate : ""
    }

    static func originDisplayText(for clip: StudyClip) -> String {
        "\(clip.skill.displayName) · \(StudyClipSourceOrganizer.formatDisplayName(for: clip.sourceTest))"
    }

    static func scopeLabel(for filter: ClipNavigationFilter) -> String {
        switch filter {
        case .all: "all"
        case .skill(let skill): "skill:\(skill.rawValue)"
        case .source(let skill, let source): "source:\(skill.rawValue):\(source)"
        case .unclassified(let skill): "unclassified:\(skill.rawValue)"
        }
    }

    static func localTimestampString(for date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func truncatedLabel(_ text: String, maxChars: Int = 36) -> String {
        let trimmed = text.dsTrimmed
        return (trimmed.count > maxChars && maxChars > 1) ? (String(trimmed.prefix(maxChars - 1)) + "…") : trimmed
    }

    static func parseSprintMode(_ raw: String) -> (enter: Bool, autoReveal: Bool) {
        let mode = raw.dsTrimmed.lowercased()
        return (["1", "true", "revealed"].contains(mode), mode == "revealed")
    }

    static func consume(_ action: () -> Void) -> Bool {
        action()
        return true
    }

    static func elapsedMs(since startNs: UInt64) -> Double {
        let now = RuntimePerfSampler.monotonicUptimeNanoseconds()
        return Double(now >= startNs ? (now - startNs) : 0) / 1_000_000.0
    }

    static func proseText(
        _ text: String, font: Font = DS.Font.body, color: Color = DS.Color.inkSecondary,
        lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline
    ) -> some View {
        Text(text).font(font).foregroundStyle(color).lineSpacing(lineSpacing)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    static func errorBanner(
        _ message: String, isBar: Bool = false,
        onRetry: (() -> Void)? = nil, onDismiss: @escaping () -> Void
    ) -> some View {
        DSInlineBanner(message, icon: .warning, style: isBar ? .bar : .compact) {
            if let onRetry { DSTextButton("重试", flushRail: .horizontal, slotHeight: DS.Font.lh20, action: onRetry) }
            DSIconButton(.xmark, label: "关闭错误提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline, action: onDismiss)
        }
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

enum ClipConsolidationReadiness: Equatable, Sendable {
    case masteredFresh
    case masteredSpotCheckDue(days: Int)
    case readyNew
    case readyForNextStep(streak: Int)
    case coolingDown(streak: Int, remainingDays: Int)

    static func evaluate(for clip: StudyClip, now: Date = Date(), calendar: Calendar = .current) -> Self {
        let target = StudyClipConsolidationEngine.masteryTargetStreak
        if clip.isMastered {
            let days = StudyClipConsolidationEngine.daysSinceLastVerification(for: clip, now: now, calendar: calendar) ?? 0
            return days >= StudyClipConsolidationEngine.longTermSpotCheckDays ? .masteredSpotCheckDue(days: days) : .masteredFresh
        }
        let streak = min(max(0, clip.recallStreak), max(0, target - 1))
        guard streak > 0 else { return .readyNew }
        let required = streak == 1 ? 2 : 7
        let elapsed = StudyClipConsolidationEngine.parseLocalTimestamp(clip.lastRecalledAt ?? clip.updatedAt, calendar: calendar).map {
            max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: $0), to: calendar.startOfDay(for: now)).day ?? 0)
        } ?? required
        let remaining = max(0, required - elapsed)
        return remaining == 0 ? .readyForNextStep(streak: streak) : .coolingDown(streak: streak, remainingDays: remaining)
    }

    var compactLabel: String {
        let t = StudyClipConsolidationEngine.masteryTargetStreak
        switch self {
        case .masteredFresh: return "已掌握"
        case .masteredSpotCheckDue: return "待抽查"
        case .readyNew: return "0/\(t) · 待巩固"
        case .readyForNextStep(let s): return "\(s)/\(t) · 可复验"
        case .coolingDown(let s, let d): return "\(s)/\(t) · \(d)天后复验"
        }
    }

    var shortRowStatus: String? {
        let t = StudyClipConsolidationEngine.masteryTargetStreak
        switch self {
        case .readyForNextStep(let s), .coolingDown(let s, _): return "\(s)/\(t)"
        default: return nil
        }
    }

    var isAccented: Bool {
        if case .masteredSpotCheckDue = self { return true }
        if case .readyForNextStep = self { return true }
        return false
    }

    var isMastered: Bool {
        if case .masteredFresh = self { return true }
        if case .masteredSpotCheckDue = self { return true }
        return false
    }

    var detailTooltip: String {
        let t = StudyClipConsolidationEngine.masteryTargetStreak
        let spot = StudyClipConsolidationEngine.longTermSpotCheckDays
        switch self {
        case .masteredFresh: return "已掌握（连续 \(t) 次间隔复验通过；满 \(spot) 天后将自动进入远期抽查）"
        case .masteredSpotCheckDue(let days): return "距上次验证已满 \(days) 天，已纳入巩固远期抽查队列"
        case .readyNew: return "尚未开始巩固，连续 \(t) 次间隔复验通过后将自动掌握"
        case .readyForNextStep(let s): return "已完成 \(s)/\(t) 次复验且冷却已结束，可在巩固中继续复验"
        case .coolingDown(let s, let d): return "已完成 \(s)/\(t) 次复验，\(d) 天后进入下次复验；也可提前加练热身"
        }
    }
}

@MainActor
enum ClipsShortcutText {
    static func key(for action: WorkbenchShortcutAction, whileTyping: Bool = false, requireCommandForBareKey: Bool = false) -> String {
        let b = WorkbenchPreferencesStore.shared.binding(for: action)
        switch action {
        case .replayAudio: return (whileTyping || requireCommandForBareKey) ? b.commandCompanionBinding.displayText : b.displayText
        case .revealAnswer: return whileTyping ? b.optionCompanionBinding.displayText : b.displayText
        case .showHint: return (whileTyping && !b.isSafeWhileTyping) ? b.optionCompanionBinding.displayText : b.displayText
        default: return b.displayText
        }
    }

    static var replaySentenceKey: String {
        WorkbenchPreferencesStore.shared.binding(for: .replayAudio).commandCompanionBinding.shiftCompanionBinding.displayText
    }

    static func withKey(_ label: String, _ shortcut: String) -> String { "\(label)（\(shortcut)）" }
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

final class ClipAsyncWriteQueue: @unchecked Sendable {
    static let shared = ClipAsyncWriteQueue()
    private let queue = DispatchQueue(label: "ielts.workbench.clips.db-writes", qos: .userInitiated)
    private init() {}

    func enqueue<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let inheritedTrace = ObsTraceScope.current
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                cont.resume(with: Result {
                    try ObsTraceScope.withTrace(inheritedTrace) { try operation() }
                })
            }
        }
    }

    func enqueueDetached<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T,
        onComplete: (@MainActor @Sendable (Result<T, Error>) -> Void)? = nil
    ) {
        let inheritedTrace = ObsTraceScope.current
        queue.async {
            let result = Result {
                try ObsTraceScope.withTrace(inheritedTrace) { try operation() }
            }
            if let onComplete {
                ObsTraceScope.withTrace(inheritedTrace) {
                    Task { @MainActor in onComplete(result) }
                }
            }
        }
    }
}

enum ClipContextHighlighter {
    private struct CacheKey: Hashable {
        let clip: ClipTextKey
        let isDarkMode: Bool
    }

    private static let cache = BoundedValueCache<CacheKey, AttributedString>(countLimit: 64)

    static func highlightedSentence(
        for clip: StudyClip, colorScheme: ColorScheme = .light, metadata: PreparedClipConsolidationMetadata? = nil
    ) -> AttributedString {
        cache.getOrInsert(CacheKey(clip: ClipTextKey(clip), isDarkMode: colorScheme == .dark)) {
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
