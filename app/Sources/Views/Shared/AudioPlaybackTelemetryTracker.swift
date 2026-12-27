import Foundation
import IELTSData

public struct AudioTrackContext: Equatable, Hashable, Sendable {
    public var skill: String
    public var entityType: String
    public var entityId: Int64
    public var legacyLogId: Int64
    public var partIndex: Int
    public var speakingTurnId: Int64?
    public var reviewDrillId: Int64?
    public var barSurface: String
    public var trackKind: String
    public var audioTakeId: Int64?
    public var audioLocalPath: String
    public var trackDurationSec: Double?
    public var spanTriggerPrefix: String?
    public var spanTimeOffsetSec: Double

    public init(
        skill: String,
        entityType: String,
        entityId: Int64,
        legacyLogId: Int64? = nil,
        partIndex: Int = 1,
        speakingTurnId: Int64? = nil,
        reviewDrillId: Int64? = nil,
        barSurface: String,
        trackKind: String,
        audioTakeId: Int64? = nil,
        audioLocalPath: String = "",
        trackDurationSec: Double? = nil,
        spanTriggerPrefix: String? = nil,
        spanTimeOffsetSec: Double = 0
    ) {
        self.skill = skill
        self.entityType = entityType
        self.entityId = entityId
        self.legacyLogId = legacyLogId ?? entityId
        self.partIndex = partIndex
        self.speakingTurnId = speakingTurnId
        self.reviewDrillId = reviewDrillId
        self.barSurface = barSurface
        self.trackKind = trackKind
        self.audioTakeId = audioTakeId
        self.audioLocalPath = audioLocalPath
        self.trackDurationSec = trackDurationSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.spanTriggerPrefix = spanTriggerPrefix?.dsNonEmpty
        self.spanTimeOffsetSec = (spanTimeOffsetSec.isFinite && spanTimeOffsetSec > 0) ? spanTimeOffsetSec : 0
    }

    public func isSameTrackIdentity(as other: AudioTrackContext) -> Bool {
        skill == other.skill
            && entityType == other.entityType
            && entityId == other.entityId
            && speakingTurnId == other.speakingTurnId
            && reviewDrillId == other.reviewDrillId
            && barSurface == other.barSurface
            && trackKind == other.trackKind
            && audioLocalPath == other.audioLocalPath
    }

    public static func normalizedAudioPath(from url: URL?, explicitRelativePath: String = "") -> String {
        if let explicit = explicitRelativePath.dsNonEmpty {
            return explicit
        }
        guard let url else { return "" }
        let path = url.path
        if let range = path.range(of: "/attachments/") {
            return "attachments/" + String(path[range.upperBound...])
        }
        return url.lastPathComponent
    }
}

@MainActor
public final class AudioPlaybackTelemetryTracker {
    private struct ActiveSpanState {
        let context: AudioTrackContext
        let playSessionId: String
        let startSec: Double
        let startUptimeNs: UInt64
        let playbackRate: Double
        let trigger: String
    }

    private weak var explicitRecorder: ObservabilityRecorder?
    public var onPlaySpanCompleted: ((ObsAudioPlaySpanDraft) -> Void)?

    public private(set) var context: AudioTrackContext?
    public private(set) var activePlaySessionId: String?
    public private(set) var maxReachedSec: Double = 0

    private var activeSpan: ActiveSpanState?
    private var listenedIntervals: [(start: Double, end: Double)] = []
    private var isScrubbing = false
    private var scrubStartSec: Double?
    private var scrubWasPlaying = false

    public init(recorder: ObservabilityRecorder? = nil) {
        self.explicitRecorder = recorder
    }

    public var hasActiveSpan: Bool { activeSpan != nil }
    public var isScrubActive: Bool { isScrubbing }

    private var resolvedRecorder: ObservabilityRecorder? {
        explicitRecorder ?? ObservabilityLifecycleBridge.shared.recorder
    }

    public func attachRecorder(_ recorder: ObservabilityRecorder?) {
        explicitRecorder = recorder
    }

    public func setContext(
        _ next: AudioTrackContext?,
        currentPositionSec: Double? = nil,
        wasPlaying: Bool = false,
        endReason: String = "track_switch",
        emitTrackSwitch: Bool = false,
        trigger: String = "track_switch"
    ) {
        let prev = context
        let changedTrack: Bool = {
            switch (prev, next) {
            case (nil, nil): return false
            case (let lhs?, let rhs?): return !lhs.isSameTrackIdentity(as: rhs)
            default: return true
            }
        }()

        if changedTrack {
            if let prev {
                flushSpan(endSec: currentPositionSec, endReason: endReason)
                if emitTrackSwitch, let next {
                    var meta: [String: String] = [
                        "from_track_kind": prev.trackKind,
                        "to_track_kind": next.trackKind,
                        "from_bar_surface": prev.barSurface,
                        "to_bar_surface": next.barSurface,
                        "from_part": "\(prev.partIndex)",
                        "to_part": "\(next.partIndex)",
                    ]
                    if let fromTurn = prev.speakingTurnId { meta["from_turn_id"] = "\(fromTurn)" }
                    if let toTurn = next.speakingTurnId { meta["to_turn_id"] = "\(toTurn)" }
                    if maxReachedSec > 0 { meta["max_reached_sec"] = Self.formatSec(maxReachedSec) }
                    emitEvent(
                        action: .trackSwitch,
                        context: prev,
                        playSessionId: activePlaySessionId ?? "",
                        fromSec: currentPositionSec,
                        toSec: nil,
                        deltaSec: nil,
                        fromRate: nil,
                        toRate: nil,
                        wasPlaying: wasPlaying,
                        trigger: trigger,
                        endReason: endReason,
                        meta: meta
                    )
                }
            }
            resetPlaySessionState()
        }

        context = next
    }

    public func updateDuration(_ durationSec: Double?) {
        guard let clean = durationSec.flatMap({ ($0.isFinite && $0 > 0) ? $0 : nil }) else { return }
        context?.trackDurationSec = clean
    }

    public func updateSpanTimeOffset(_ offsetSec: Double) {
        context?.spanTimeOffsetSec = (offsetSec.isFinite && offsetSec > 0) ? offsetSec : 0
    }

    public func updatePartIndex(_ partIndex: Int) {
        context?.partIndex = partIndex
    }

    public func updateAudioLocalPath(_ path: String) {
        guard !path.isEmpty else { return }
        context?.audioLocalPath = path
    }

    public func notePlaybackProgress(_ positionSec: Double) {
        guard positionSec.isFinite, positionSec >= 0 else { return }
        if positionSec > maxReachedSec {
            maxReachedSec = positionSec
        }
    }

    public nonisolated static func classifyPlayAction(
        fromSec: Double,
        durationSec: Double?
    ) -> ObsAudioEventAction {
        let safePos = fromSec.isFinite ? max(0, fromSec) : 0
        if let dur = durationSec, dur.isFinite, dur > 0 {
            if safePos >= max(0.1, dur - 0.5) {
                return .replayFromEnd
            }
            if safePos > 0.1 {
                return .resume
            }
            return .play
        }
        return safePos > 0.1 ? .resume : .play
    }

    public func recordPlayStarted(
        fromSec: Double,
        toSec: Double? = nil,
        playbackRate: Float,
        trigger: String,
        actionOverride: ObsAudioEventAction? = nil,
        contextOverride: AudioTrackContext? = nil,
        meta: [String: String]? = nil
    ) {
        guard let ctx = resolvedContext(contextOverride) else { return }
        let safeFrom = Self.safeSec(fromSec)
        let safeTo = Self.safeSec(toSec ?? safeFrom)
        if activeSpan != nil {
            flushSpan(endSec: safeFrom, endReason: "restart")
        }
        let action = actionOverride ?? Self.classifyPlayAction(fromSec: safeFrom, durationSec: ctx.trackDurationSec)
        if action == .replayFromEnd {
            resetPlaySessionState()
        }
        let playSession = ensurePlaySessionId()
        emitEvent(
            action: action,
            context: ctx,
            playSessionId: playSession,
            fromSec: safeFrom,
            toSec: safeTo,
            deltaSec: safeTo - safeFrom,
            fromRate: nil,
            toRate: Double(playbackRate),
            wasPlaying: false,
            trigger: trigger,
            endReason: "",
            meta: meta
        )
        openSpan(at: safeTo, playbackRate: playbackRate, trigger: trigger, context: ctx, playSessionId: playSession)
    }

    public func reopenSpanAfterTransition(
        at startSec: Double,
        playbackRate: Float,
        trigger: String,
        contextOverride: AudioTrackContext? = nil
    ) {
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        openSpan(at: Self.safeSec(startSec), playbackRate: playbackRate, trigger: trigger, context: ctx, playSessionId: playSession)
    }

    public func recordPause(
        at positionSec: Double,
        wasPlaying: Bool,
        trigger: String = "play_button",
        endReason: String = "pause",
        contextOverride: AudioTrackContext? = nil
    ) {
        flushAndEmitStopOrPause(
            action: .pause,
            at: positionSec,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: endReason,
            contextOverride: contextOverride
        ) {
            activePlaySessionId ?? ensurePlaySessionId()
        }
    }

    public func recordStop(
        at positionSec: Double,
        wasPlaying: Bool,
        trigger: String = "stop",
        endReason: String = "stop",
        contextOverride: AudioTrackContext? = nil
    ) {
        flushAndEmitStopOrPause(
            action: .stop,
            at: positionSec,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: endReason,
            contextOverride: contextOverride
        ) {
            (wasPlaying || activePlaySessionId != nil) ? (activePlaySessionId ?? "") : nil
        }
        resetPlaySessionState()
    }

    private func flushAndEmitStopOrPause(
        action: ObsAudioEventAction,
        at positionSec: Double,
        wasPlaying: Bool,
        trigger: String,
        endReason: String,
        contextOverride: AudioTrackContext?,
        resolvePlaySessionId: () -> String?
    ) {
        let ctx = resolvedContext(contextOverride)
        let safePos = Self.safeSec(positionSec)
        flushSpan(endSec: safePos, endReason: endReason)
        guard let ctx, let playSession = resolvePlaySessionId() else { return }
        let meta: [String: String]? = maxReachedSec > 0
            ? ["max_reached_sec": Self.formatSec(maxReachedSec)]
            : nil
        emitEvent(
            action: action,
            context: ctx,
            playSessionId: playSession,
            fromSec: safePos,
            toSec: safePos,
            deltaSec: 0,
            fromRate: nil,
            toRate: nil,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: endReason,
            meta: meta
        )
    }

    public func recordComplete(
        at endSec: Double,
        trigger: String = "playback_end",
        contextOverride: AudioTrackContext? = nil
    ) {
        let ctx = resolvedContext(contextOverride)
        let safeEnd = Self.safeSec(endSec)
        let spanStart = activeSpan?.startSec ?? safeEnd
        flushSpan(endSec: safeEnd, endReason: "complete")
        if let ctx {
            let playSession = activePlaySessionId ?? ensurePlaySessionId()
            var meta: [String: String] = ["max_reached_sec": Self.formatSec(max(maxReachedSec, safeEnd))]
            if let coverage = currentCoverageRatio(durationSec: ctx.trackDurationSec) {
                meta["coverage_ratio"] = String(format: "%.4f", coverage)
            }
            emitEvent(
                action: .complete,
                context: ctx,
                playSessionId: playSession,
                fromSec: spanStart,
                toSec: safeEnd,
                deltaSec: safeEnd - spanStart,
                fromRate: nil,
                toRate: nil,
                wasPlaying: true,
                trigger: trigger,
                endReason: "complete",
                meta: meta
            )
        }
        resetPlaySessionState()
    }

    public func recordSkip(
        fromSec: Double,
        toSec: Double,
        requestedDelta: Double,
        wasPlaying: Bool,
        trigger: String = "skip",
        contextOverride: AudioTrackContext? = nil
    ) {
        let action: ObsAudioEventAction = requestedDelta < 0 ? .skipBackward : .skipForward
        let safeFrom = Self.safeSec(fromSec)
        let safeTo = Self.safeSec(toSec)
        let actualDelta = ((safeTo - safeFrom) * 1000.0).rounded() / 1000.0
        let meta: [String: String]? = abs(actualDelta - requestedDelta) > 0.05
            ? ["requested_delta_sec": Self.formatSec(requestedDelta)]
            : nil
        recordSeek(
            fromSec: safeFrom,
            toSec: safeTo,
            wasPlaying: wasPlaying,
            trigger: trigger,
            action: action,
            contextOverride: contextOverride,
            meta: meta
        )
    }

    public func recordScrubStart(
        at fromSec: Double,
        wasPlaying: Bool,
        trigger: String = "scrubber",
        contextOverride: AudioTrackContext? = nil
    ) {
        guard !isScrubbing else { return }
        let safeFrom = Self.safeSec(fromSec)
        if wasPlaying {
            flushSpan(endSec: safeFrom, endReason: "scrub")
        }
        isScrubbing = true
        scrubStartSec = safeFrom
        scrubWasPlaying = wasPlaying
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        emitEvent(
            action: .scrubStart,
            context: ctx,
            playSessionId: playSession,
            fromSec: safeFrom,
            toSec: nil,
            deltaSec: nil,
            fromRate: nil,
            toRate: nil,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: "",
            meta: nil
        )
    }

    public func recordScrubCommit(
        fromSec fallbackFromSec: Double,
        toSec: Double,
        wasPlaying: Bool,
        trigger: String = "scrubber",
        contextOverride: AudioTrackContext? = nil
    ) {
        let startSec = scrubStartSec ?? Self.safeSec(fallbackFromSec)
        let resolvedWasPlaying = isScrubbing ? scrubWasPlaying : wasPlaying
        isScrubbing = false
        scrubStartSec = nil
        scrubWasPlaying = false

        let safeTo = Self.safeSec(toSec)
        if activeSpan != nil {
            flushSpan(endSec: startSec, endReason: "scrub")
        }
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        emitEvent(
            action: .scrubCommit,
            context: ctx,
            playSessionId: playSession,
            fromSec: startSec,
            toSec: safeTo,
            deltaSec: ((safeTo - startSec) * 1000.0).rounded() / 1000.0,
            fromRate: nil,
            toRate: nil,
            wasPlaying: resolvedWasPlaying,
            trigger: trigger,
            endReason: resolvedWasPlaying ? "scrub" : "",
            meta: nil
        )
    }

    public func recordScrubCancel(
        at currentSec: Double,
        wasPlaying: Bool,
        trigger: String = "scrubber",
        contextOverride: AudioTrackContext? = nil,
        reopenSpanIfPlaying: Bool = false,
        playbackRate: Float = 1.0
    ) {
        guard isScrubbing || scrubStartSec != nil else { return }
        let startSec = scrubStartSec ?? Self.safeSec(currentSec)
        let resolvedWasPlaying = scrubWasPlaying || wasPlaying
        isScrubbing = false
        scrubStartSec = nil
        scrubWasPlaying = false

        let safeCurrent = Self.safeSec(currentSec)
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = activePlaySessionId ?? ensurePlaySessionId()
        emitEvent(
            action: .scrubCancel,
            context: ctx,
            playSessionId: playSession,
            fromSec: startSec,
            toSec: safeCurrent,
            deltaSec: ((safeCurrent - startSec) * 1000.0).rounded() / 1000.0,
            fromRate: nil,
            toRate: nil,
            wasPlaying: resolvedWasPlaying,
            trigger: trigger,
            endReason: "scrub_cancel",
            meta: nil
        )
        if reopenSpanIfPlaying && wasPlaying {
            openSpan(
                at: safeCurrent,
                playbackRate: playbackRate,
                trigger: "scrub_cancel",
                context: ctx,
                playSessionId: playSession
            )
        }
    }

    public func recordSeek(
        fromSec: Double,
        toSec: Double,
        wasPlaying: Bool,
        trigger: String,
        action: ObsAudioEventAction = .seek,
        contextOverride: AudioTrackContext? = nil,
        meta: [String: String]? = nil
    ) {
        let safeFrom = Self.safeSec(fromSec)
        let safeTo = Self.safeSec(toSec)
        if wasPlaying {
            flushSpan(endSec: safeFrom, endReason: action.rawValue)
        }
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        emitEvent(
            action: action,
            context: ctx,
            playSessionId: playSession,
            fromSec: safeFrom,
            toSec: safeTo,
            deltaSec: ((safeTo - safeFrom) * 1000.0).rounded() / 1000.0,
            fromRate: nil,
            toRate: nil,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: wasPlaying ? action.rawValue : "",
            meta: meta
        )
    }

    public func recordMarkerClick(
        fromSec: Double,
        toSec: Double,
        wasPlaying: Bool,
        qNum: Int? = nil,
        part: Int? = nil,
        contextOverride: AudioTrackContext? = nil
    ) {
        var meta: [String: String] = [:]
        if let qNum { meta["q_num"] = "\(qNum)" }
        if let part { meta["part"] = "\(part)" }
        recordSeek(
            fromSec: fromSec,
            toSec: toSec,
            wasPlaying: wasPlaying,
            trigger: "marker_tick",
            action: .markerClick,
            contextOverride: contextOverride,
            meta: meta.isEmpty ? nil : meta
        )
    }

    public func recordRateChange(
        fromRate: Float,
        toRate: Float,
        at positionSec: Double,
        wasPlaying: Bool,
        trigger: String = "speed_menu",
        contextOverride: AudioTrackContext? = nil,
        manageSpans: Bool = true
    ) {
        let safePos = Self.safeSec(positionSec)
        if manageSpans && wasPlaying {
            flushSpan(endSec: safePos, endReason: "rate_change")
        }
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        emitEvent(
            action: .rateChange,
            context: ctx,
            playSessionId: playSession,
            fromSec: safePos,
            toSec: safePos,
            deltaSec: 0,
            fromRate: Double(fromRate),
            toRate: Double(toRate),
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: wasPlaying ? "rate_change" : "",
            meta: nil
        )
        if manageSpans && wasPlaying {
            openSpan(at: safePos, playbackRate: toRate, trigger: "rate_change", context: ctx, playSessionId: playSession)
        }
    }

    public func recordRetry(
        at positionSec: Double,
        previousError: String? = nil,
        trigger: String = "retry_button",
        contextOverride: AudioTrackContext? = nil
    ) {
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = ensurePlaySessionId()
        let meta: [String: String]? = previousError?.dsNonEmpty.map {
            ["previous_error": ObsSanitizer.sanitizeText($0, maxLength: 256)]
        }
        emitEvent(
            action: .retry,
            context: ctx,
            playSessionId: playSession,
            fromSec: Self.safeSec(positionSec),
            toSec: nil,
            deltaSec: nil,
            fromRate: nil,
            toRate: nil,
            wasPlaying: false,
            trigger: trigger,
            endReason: "retry",
            meta: meta
        )
    }

    public func recordLoadError(
        code: String,
        message: String,
        at positionSec: Double,
        wasPlaying: Bool,
        contextOverride: AudioTrackContext? = nil
    ) {
        let safePos = Self.safeSec(positionSec)
        flushSpan(endSec: safePos, endReason: "error")
        guard let ctx = resolvedContext(contextOverride) else { return }
        let playSession = activePlaySessionId ?? ""
        emitEvent(
            action: .loadError,
            context: ctx,
            playSessionId: playSession,
            fromSec: safePos,
            toSec: nil,
            deltaSec: nil,
            fromRate: nil,
            toRate: nil,
            wasPlaying: wasPlaying,
            trigger: "load",
            endReason: code,
            meta: [
                "code": code,
                "message": ObsSanitizer.sanitizeText(message, maxLength: 256),
            ]
        )
    }

    public func flushForLifecycle(
        at positionSec: Double,
        isStillPlaying: Bool,
        playbackRate: Float,
        endReason: String
    ) {
        let safePos = Self.safeSec(positionSec)
        let hadSpan = activeSpan != nil
        flushSpan(endSec: safePos, endReason: endReason)
        if hadSpan && isStillPlaying, let ctx = context {
            let playSession = ensurePlaySessionId()
            openSpan(
                at: safePos,
                playbackRate: playbackRate,
                trigger: "\(endReason)_continue",
                context: ctx,
                playSessionId: playSession
            )
        } else if !isStillPlaying {
            resetPlaySessionState()
        }
    }

    public func flushSpan(endSec explicitEnd: Double? = nil, endReason: String) {
        guard let span = activeSpan else { return }
        activeSpan = nil

        guard let resolvedEnd = explicitEnd, resolvedEnd.isFinite else { return }
        let rawEnd = max(0, resolvedEnd)
        let dur = context?.trackDurationSec ?? span.context.trackDurationSec
        let safeEnd = dur.map { min(rawEnd, $0) } ?? rawEnd
        guard safeEnd - span.startSec >= ObsAudioPlaySpanDraft.minimumPersistedDurationSec else { return }

        if safeEnd > maxReachedSec {
            maxReachedSec = safeEnd
        }
        recordListenedInterval(start: span.startSec, end: safeEnd)
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let wallMs = Int((Double(nowNs >= span.startUptimeNs ? (nowNs - span.startUptimeNs) : 0) / 1_000_000.0).rounded())
        let coverage = currentCoverageRatio(durationSec: dur)
        let resolvedPath = !span.context.audioLocalPath.isEmpty
            ? span.context.audioLocalPath
            : (context?.audioLocalPath ?? "")
        let resolvedTakeId = context?.audioTakeId ?? span.context.audioTakeId
        let fullTrigger = span.context.spanTriggerPrefix.map { "\($0)\(span.trigger)" } ?? span.trigger
        let rawOffset = (context?.isSameTrackIdentity(as: span.context) == true ? context?.spanTimeOffsetSec : nil)
            ?? span.context.spanTimeOffsetSec
        let spanOffset = (rawOffset.isFinite && rawOffset > 0) ? rawOffset : 0
        let persistedStartSec = span.startSec + spanOffset
        let persistedEndSec = safeEnd + spanOffset

        let draft = ObsAudioPlaySpanDraft(
            logId: span.context.legacyLogId,
            partIndex: span.context.partIndex,
            startSec: persistedStartSec,
            endSec: persistedEndSec,
            playbackRate: span.playbackRate,
            trigger: fullTrigger,
            skill: span.context.skill,
            entityType: span.context.entityType,
            entityId: span.context.entityId,
            speakingTurnId: span.context.speakingTurnId,
            reviewDrillId: span.context.reviewDrillId,
            barSurface: span.context.barSurface,
            trackKind: span.context.trackKind,
            audioTakeId: resolvedTakeId,
            audioLocalPath: resolvedPath,
            playSessionId: span.playSessionId,
            trackDurationSec: dur,
            wallListenedMs: wallMs,
            endReason: endReason,
            coverageRatio: coverage,
            coordSpace: ObsAudioPlaySpanDraft.coordSpaceAbsolute
        )

        if let onPlaySpanCompleted {
            onPlaySpanCompleted(draft)
        } else {
            resolvedRecorder?.recordAudioSpan(draft)
        }
    }

    public func reset(endSec: Double? = nil, endReason: String = "cleanup") {
        flushSpan(endSec: endSec, endReason: endReason)
        resetPlaySessionState()
        context = nil
    }

    private func openSpan(
        at startSec: Double,
        playbackRate: Float,
        trigger: String,
        context: AudioTrackContext,
        playSessionId: String
    ) {
        let rate = (playbackRate.isFinite && playbackRate > 0) ? Double(playbackRate) : 1.0
        activeSpan = ActiveSpanState(
            context: context,
            playSessionId: playSessionId,
            startSec: startSec,
            startUptimeNs: RuntimePerfSampler.monotonicUptimeNanoseconds(),
            playbackRate: rate,
            trigger: trigger
        )
        if startSec > maxReachedSec {
            maxReachedSec = startSec
        }
    }

    private func emitEvent(
        action: ObsAudioEventAction,
        context: AudioTrackContext,
        playSessionId: String,
        fromSec: Double?,
        toSec: Double?,
        deltaSec: Double?,
        fromRate: Double?,
        toRate: Double?,
        wasPlaying: Bool?,
        trigger: String,
        endReason: String,
        meta: [String: String]?
    ) {
        guard let recorder = resolvedRecorder else { return }
        let sanitizedMeta = ObsSanitizer.sanitizeMetaDictionary(meta)
        let metaJSON = ObsCompactJSON.encodeDictionary(sanitizedMeta)
        let draft = ObsAudioEventDraft(
            playSessionId: playSessionId,
            source: "native",
            skill: context.skill,
            barSurface: context.barSurface,
            entityType: context.entityType,
            entityId: context.entityId,
            speakingTurnId: context.speakingTurnId,
            reviewDrillId: context.reviewDrillId,
            trackKind: context.trackKind,
            audioTakeId: context.audioTakeId,
            audioLocalPath: context.audioLocalPath,
            action: action,
            fromSec: fromSec,
            toSec: toSec,
            deltaSec: deltaSec,
            trackDurationSec: context.trackDurationSec,
            fromRate: fromRate,
            toRate: toRate,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: endReason,
            metaJSON: metaJSON
        )
        recorder.recordAudioEvent(draft)
    }

    private func resolvedContext(_ override: AudioTrackContext?) -> AudioTrackContext? {
        override ?? context
    }

    @discardableResult
    private func ensurePlaySessionId() -> String {
        if let existing = activePlaySessionId, !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        activePlaySessionId = created
        return created
    }

    private func resetPlaySessionState() {
        activePlaySessionId = nil
        maxReachedSec = 0
        listenedIntervals.removeAll(keepingCapacity: false)
        isScrubbing = false
        scrubStartSec = nil
        scrubWasPlaying = false
    }

    private func recordListenedInterval(start: Double, end: Double) {
        guard start.isFinite, end.isFinite, end > start else { return }
        listenedIntervals.append((start: start, end: end))
        guard listenedIntervals.count > 1 else { return }
        listenedIntervals.sort { $0.start < $1.start }
        var merged: [(start: Double, end: Double)] = []
        merged.reserveCapacity(listenedIntervals.count)
        for interval in listenedIntervals {
            if let last = merged.last, interval.start <= last.end + 0.05 {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        listenedIntervals = merged
    }

    private func currentCoverageRatio(durationSec: Double?) -> Double? {
        guard let dur = durationSec, dur.isFinite, dur > 0 else { return nil }
        let uniqueSec = listenedIntervals.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        guard uniqueSec > 0 else { return 0 }
        return min(1.0, max(0.0, ((uniqueSec / dur) * 10_000.0).rounded() / 10_000.0))
    }

    private static func safeSec(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(0, (value * 1000.0).rounded() / 1000.0)
    }

    private static func formatSec(_ value: Double) -> String {
        guard value.isFinite else { return "0.00" }
        return String(format: "%.2f", value)
    }
}
