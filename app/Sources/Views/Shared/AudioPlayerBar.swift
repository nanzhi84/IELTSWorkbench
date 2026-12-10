import Foundation
import SwiftUI

@MainActor
public final class AudioPlaybackTimeState: ObservableObject {
    @Published public private(set) var currentTime: Double = 0

    @discardableResult
    public func update(_ seconds: Double) -> Bool {
        let safe = LocalAudioPlaybackEngine.finiteNonNegative(seconds)
        let changed = abs(currentTime - safe) >= 0.05 || (safe == 0 && currentTime != 0)
        if changed { currentTime = safe }
        return changed
    }
}

@MainActor
public final class AudioPlaybackWholeSecondState: ObservableObject {
    @Published public private(set) var displayedSecond = 0

    public func update(seconds: Double) {
        let wholeSec = Int(min(LocalAudioPlaybackEngine.finiteNonNegative(seconds), 359_999).rounded(.down))
        if displayedSecond != wholeSec { displayedSecond = wholeSec }
    }
}

public enum AudioPlayerBarMetrics { public static let standardHeight: CGFloat = DS.Space.s16 }

public enum AudioPlayerFormatting {
    public nonisolated static func formatTime(_ seconds: Double) -> String {
        (seconds.isFinite && seconds >= 0) ? formatWholeSeconds(Int(min(seconds, 359_999).rounded(.down))) : "00:00"
    }

    public nonisolated static func formatWholeSeconds(_ totalSeconds: Int) -> String {
        let safe = max(0, min(totalSeconds, 359_999))
        return String(format: "%02d:%02d", safe / 60, safe % 60)
    }

    public nonisolated static func formatRate(_ rate: Float) -> String {
        guard rate.isFinite else { return "1.0x" }
        if abs(rate - 1.0) < 0.01 { return "1.0x" }
        if abs(rate - 1.5) < 0.01 { return "1.5x" }
        return String(format: "%.2gx", rate)
    }
}

public struct AudioScrubberDivider: Identifiable, Equatable, Sendable {
    public let id: String
    public let seconds: Double
    init(id: String, seconds: Double) {
        self.id = id
        self.seconds = LocalAudioPlaybackEngine.finiteNonNegative(seconds)
    }
}

public struct AudioScrubberMarker: Identifiable, Equatable, Sendable {
    public let id: String
    public let tooltip: String
    public let accessibilityLabel: String
    public let seconds: Double

    init(id: String, seconds: Double, tooltip: String, accessibilityLabel: String) {
        self.id = id
        self.seconds = LocalAudioPlaybackEngine.finiteNonNegative(seconds)
        self.tooltip = tooltip
        self.accessibilityLabel = accessibilityLabel
    }
}

public enum AudioPlayerSecondaryControlsVisibility: Hashable, Sendable { case intentRevealed, persistent }

@ViewBuilder
private func adaptiveBarRow<Primary: View, Trailing: View>(
    spacing: CGFloat, trailing: Trailing, @ViewBuilder primary: () -> Primary
) -> some View {
    let row = HStack(alignment: .center, spacing: spacing) { primary() }
    if Trailing.self == EmptyView.self {
        HStack(spacing: 0) {
            row
            Spacer(minLength: DS.Space.s2)
        }
    } else {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                row
                Spacer(minLength: 0)
                trailing.fixedSize()
            }
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                row.frame(maxWidth: .infinity, alignment: .leading)
                trailing.fixedSize().frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

public struct AudioPlayerBar<Trailing: View>: View {
    public typealias SecondaryControlsVisibility = AudioPlayerSecondaryControlsVisibility

    var timeState: AudioPlaybackTimeState
    var wholeSecondState: AudioPlaybackWholeSecondState
    var isActiveTrack: Bool = true
    var isPlaying: Bool
    var isLoading: Bool = false
    var isPlayEnabled: Bool = true
    var isScrubEnabled: Bool = true
    var isSkipEnabled: Bool = true
    var isSpeedMenuEnabled: Bool = true
    var isTimeHighlighted: Bool = true
    var duration: Double
    var playbackRate: Float
    var supportedRates: [Float]
    var errorMessage: String? = nil
    var secondaryControls: SecondaryControlsVisibility = .intentRevealed
    var accessibilityLabel: String = "音频播放器"
    var playLabel: String = "播放"
    var pauseLabel: String = "暂停"
    var playTooltip: String = "播放"
    var pauseTooltip: String = "暂停"
    var skipBackwardTooltip: String = "快退 5 秒"
    var skipForwardTooltip: String = "快进 5 秒"
    var speedMenuDebugId: String? = nil
    var dividers: [AudioScrubberDivider] = []
    var markers: [AudioScrubberMarker] = []
    var onTogglePlayPause: () -> Void
    var onSkip: (Double) -> Void
    var onSelectPlaybackRate: (Float) -> Void
    var onScrubPreview: (Double) -> Void
    var onCommitScrub: (Double) -> Void
    var onCancelScrub: () -> Void = {}
    var onSelectMarker: ((AudioScrubberMarker) -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing

    @State private var isScrubbing = false
    @State private var scrubPreviewSeconds: Double = 0
    @State private var isSpeedMenuOpen = false

    public var body: some View {
        Group {
            if secondaryControls == .intentRevealed {
                IntentRevealContainer(isSelectedOrActive: isScrubbing || isSpeedMenuOpen, proximityOutset: 48) {
                    barContent(secondaryVisible: $0)
                }
            } else { barContent(secondaryVisible: true) }
        }
        .onDisappear {
            isSpeedMenuOpen = false
            if isScrubbing {
                isScrubbing = false
                onCancelScrub()
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private func barContent(secondaryVisible: Bool) -> some View {
        let trimmedError = errorMessage?.dsTrimmed ?? ""
        if !trimmedError.isEmpty && !isPlayEnabled && !isLoading {
            AudioPlayerStatusRow(icon: .warning, message: trimmedError, trailing: trailing)
        } else {
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                adaptiveBarRow(spacing: DS.Space.s3, trailing: trailing()) {
                    coreControls(secondaryVisible: secondaryVisible, trimmedError: trimmedError)
                }
                .frame(minHeight: DS.Space.buttonHeight, alignment: .center)

                AudioPlayerScrubberTrack(
                    timeState: timeState, isActiveTrack: isActiveTrack, isScrubEnabled: isScrubEnabled,
                    duration: duration, dividers: dividers, markers: markers,
                    isScrubbing: $isScrubbing, scrubPreviewSeconds: $scrubPreviewSeconds,
                    onScrubPreview: onScrubPreview, onCommitScrub: onCommitScrub,
                    onCancelScrub: onCancelScrub, onSelectMarker: onSelectMarker
                )
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func coreControls(secondaryVisible: Bool, trimmedError: String) -> some View {
        DSIconButton(
            isPlaying ? .pause3 : .play3, label: isPlaying ? pauseLabel : playLabel,
            tooltip: isPlaying ? pauseTooltip : playTooltip, layout: .flushSlot, iconSize: .standard,
            isAccented: isPlayEnabled, isDisabled: !isPlayEnabled, action: onTogglePlayPause
        )
        Group {
            if isActiveTrack {
                AudioPlayerActiveTimeLeaf(
                    wholeSecondState: wholeSecondState, duration: duration,
                    scrubPreviewSeconds: scrubPreviewSeconds, isHighlighted: isTimeHighlighted, isScrubbing: isScrubbing
                )
            } else {
                let elapsed = isScrubbing ? AudioPlayerFormatting.formatTime(scrubPreviewSeconds) : "00:00"
                audioTimeReadout(elapsed: elapsed, duration: duration, isHighlighted: isTimeHighlighted)
            }
        }
        .fixedSize()

        if !trimmedError.isEmpty { Reicon(.warning, size: .body, color: DS.Color.ink).help(trimmedError) }
        else if isLoading { ProgressView().controlSize(.small) }

        let cluster = HStack(spacing: DS.Space.iconSlotClusterSpacing) {
            DSIconButton(
                .backward5Seconds, label: "快退 5 秒", tooltip: skipBackwardTooltip,
                layout: .compactSlot, iconSize: .body, isDisabled: !isSkipEnabled
            ) { onSkip(-5) }
            DSIconButton(
                .forward5Seconds, label: "快进 5 秒", tooltip: skipForwardTooltip,
                layout: .compactSlot, iconSize: .body, isDisabled: !isSkipEnabled
            ) { onSkip(5) }
            if !supportedRates.isEmpty {
                DesktopMenuIconButton(
                    .more, label: "更多选项", layout: .compactSlot, iconSize: .body, debugId: speedMenuDebugId,
                    alignment: .leading, tooltip: "播放速度", isDisabled: !isSpeedMenuEnabled,
                    onOpenChanged: { if isSpeedMenuOpen != $0 { isSpeedMenuOpen = $0 } },
                    nodes: {
                        let items: [DesktopMenuNode] = supportedRates.map { rate in
                            let label = AudioPlayerFormatting.formatRate(rate)
                            return .item(id: "speed-\(label)", title: label, isSelected: abs(playbackRate - rate) < 0.01) {
                                onSelectPlaybackRate(rate)
                            }
                        }
                        return [.submenu(
                            id: "speed-submenu", title: "速度",
                            trailingText: AudioPlayerFormatting.formatRate(playbackRate), children: items
                        )]
                    }
                )
            }
        }
        if secondaryControls == .intentRevealed { cluster.intentReveal(isVisible: secondaryVisible) } else { cluster }
    }
}

extension AudioPlayerBar where Trailing == EmptyView {
    init(
        timeState: AudioPlaybackTimeState, wholeSecondState: AudioPlaybackWholeSecondState,
        isActiveTrack: Bool = true, isPlaying: Bool, isLoading: Bool = false,
        isPlayEnabled: Bool = true, isScrubEnabled: Bool = true, isSkipEnabled: Bool = true,
        isSpeedMenuEnabled: Bool = true, isTimeHighlighted: Bool = true,
        duration: Double, playbackRate: Float, supportedRates: [Float],
        errorMessage: String? = nil, secondaryControls: SecondaryControlsVisibility = .intentRevealed,
        accessibilityLabel: String = "音频播放器", playLabel: String = "播放", pauseLabel: String = "暂停",
        playTooltip: String = "播放", pauseTooltip: String = "暂停",
        skipBackwardTooltip: String = "快退 5 秒", skipForwardTooltip: String = "快进 5 秒",
        speedMenuDebugId: String? = nil, onTogglePlayPause: @escaping () -> Void, onSkip: @escaping (Double) -> Void,
        onSelectPlaybackRate: @escaping (Float) -> Void, onScrubPreview: @escaping (Double) -> Void,
        onCommitScrub: @escaping (Double) -> Void, onCancelScrub: @escaping () -> Void = {}
    ) {
        self.init(
            timeState: timeState, wholeSecondState: wholeSecondState, isActiveTrack: isActiveTrack,
            isPlaying: isPlaying, isLoading: isLoading, isPlayEnabled: isPlayEnabled,
            isScrubEnabled: isScrubEnabled, isSkipEnabled: isSkipEnabled, isSpeedMenuEnabled: isSpeedMenuEnabled,
            isTimeHighlighted: isTimeHighlighted, duration: duration, playbackRate: playbackRate,
            supportedRates: supportedRates, errorMessage: errorMessage, secondaryControls: secondaryControls,
            accessibilityLabel: accessibilityLabel, playLabel: playLabel, pauseLabel: pauseLabel,
            playTooltip: playTooltip, pauseTooltip: pauseTooltip, skipBackwardTooltip: skipBackwardTooltip,
            skipForwardTooltip: skipForwardTooltip, speedMenuDebugId: speedMenuDebugId,
            onTogglePlayPause: onTogglePlayPause, onSkip: onSkip, onSelectPlaybackRate: onSelectPlaybackRate,
            onScrubPreview: onScrubPreview, onCommitScrub: onCommitScrub, onCancelScrub: onCancelScrub
        ) { EmptyView() }
    }
}

public struct AudioPlayerStatusRow<Trailing: View>: View {
    var icon: ReiconName = .volumeSlash
    var message: String
    @ViewBuilder var trailing: () -> Trailing

    public var body: some View {
        adaptiveBarRow(spacing: DS.Space.s2, trailing: trailing()) {
            Reicon(icon, size: .body, color: DS.Color.inkSecondary)
            Text(message).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(2).truncationMode(.tail)
        }
        .frame(minHeight: AudioPlayerBarMetrics.standardHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel(message)
    }
}

extension AudioPlayerStatusRow where Trailing == EmptyView {
    init(icon: ReiconName = .volumeSlash, message: String) { self.init(icon: icon, message: message) { EmptyView() } }
}

private func audioTimeReadout(elapsed: String, duration: Double, isHighlighted: Bool) -> some View {
    HStack(spacing: DS.Space.s1) {
        Text(elapsed).foregroundStyle(isHighlighted ? DS.Color.ink : DS.Color.inkSecondary)
        Text("/").foregroundStyle(DS.Color.inkSecondary)
        Text(AudioPlayerFormatting.formatTime(duration)).foregroundStyle(DS.Color.inkSecondary)
    }
    .font(DS.Font.bodyTabular)
}

private struct AudioPlayerActiveTimeLeaf: View {
    @ObservedObject var wholeSecondState: AudioPlaybackWholeSecondState
    let duration: Double
    let scrubPreviewSeconds: Double
    let isHighlighted: Bool
    let isScrubbing: Bool

    var body: some View {
        let elapsed = isScrubbing
            ? AudioPlayerFormatting.formatTime(scrubPreviewSeconds)
            : AudioPlayerFormatting.formatWholeSeconds(wholeSecondState.displayedSecond)
        audioTimeReadout(elapsed: elapsed, duration: duration, isHighlighted: isHighlighted)
    }
}

private struct ObservedTimeLeaf<Content: View>: View {
    @ObservedObject var timeState: AudioPlaybackTimeState
    @ViewBuilder let content: (Double) -> Content
    var body: some View { content(timeState.currentTime) }
}

private struct AudioPlayerScrubberTrack: View {
    let timeState: AudioPlaybackTimeState
    let isActiveTrack: Bool
    let isScrubEnabled: Bool
    let duration: Double
    let dividers: [AudioScrubberDivider]
    let markers: [AudioScrubberMarker]
    @Binding var isScrubbing: Bool
    @Binding var scrubPreviewSeconds: Double
    let onScrubPreview: (Double) -> Void
    let onCommitScrub: (Double) -> Void
    let onCancelScrub: () -> Void
    let onSelectMarker: ((AudioScrubberMarker) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTrackHovered = false

    private func resolvedTime(_ seconds: Double, _ width: CGFloat, _ dur: Double) -> CGFloat {
        dur > 0 ? width * min(max(LocalAudioPlaybackEngine.finiteNonNegative(seconds) / dur, 0), 1) : 0
    }

    @ViewBuilder
    private func timeDriven<Content: View>(inactiveValue: Double?, @ViewBuilder _ render: @escaping (Double) -> Content) -> some View {
        if isActiveTrack { ObservedTimeLeaf(timeState: timeState) { render(isScrubbing ? scrubPreviewSeconds : $0) } }
        else if let fallback = isScrubbing ? scrubPreviewSeconds : inactiveValue { render(fallback) }
    }

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width.isFinite ? max(1, proxy.size.width) : 1
            let dur = LocalAudioPlaybackEngine.finiteNonNegative(duration)
            let canScrub = isScrubEnabled && dur > 0
            let showKnob = canScrub && (isTrackHovered || isScrubbing)

            ZStack(alignment: .leading) {
                Capsule().fill(DS.Color.hairline).frame(height: 4)
                if dur > 0 {
                    ForEach(dividers) { d in
                        if d.seconds > 0.5 && d.seconds < dur {
                            Rectangle().fill(DS.Color.inkSecondary.opacity(0.35)).frame(width: 1, height: 8)
                                .offset(x: w * (d.seconds / dur)).allowsHitTesting(false)
                        }
                    }
                }
                timeDriven(inactiveValue: nil) { secs in
                    Capsule().fill(isScrubEnabled ? DS.Color.accent : DS.Color.chartMuted)
                        .frame(width: resolvedTime(secs, w, dur), height: 4).allowsHitTesting(false)
                }
                if dur > 0 {
                    ForEach(markers) { marker in
                        Button { onSelectMarker?(marker) } label: {
                            RoundedRectangle(cornerRadius: 1) // tick
                                .fill(DS.Color.ink).frame(width: 2, height: 8).padding(DS.Space.s1).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).offset(x: max(0, min(w - 10, resolvedTime(marker.seconds, w, dur) - 5)))
                        .help(marker.tooltip).accessibilityLabel(marker.accessibilityLabel)
                    }
                }
                timeDriven(inactiveValue: 0) { secs in
                    Circle().fill(DS.Color.accent).frame(width: 12, height: 12).opacity(showKnob ? 1 : 0)
                        .offset(x: max(0, min(w - 12, resolvedTime(secs, w, dur) - 6))).allowsHitTesting(false)
                        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: showKnob)
                }
            }
            .frame(height: 20).contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard canScrub, value.location.x.isFinite else { return }
                        isScrubbing = true
                        let preview = min(max(value.location.x / w, 0), 1) * dur
                        scrubPreviewSeconds = preview
                        if isActiveTrack { onScrubPreview(preview) }
                    }
                    .onEnded { value in
                        isScrubbing = false
                        guard canScrub, value.location.x.isFinite else { return onCancelScrub() }
                        onCommitScrub(min(max(value.location.x / w, 0), 1) * dur)
                    }
            )
            .dsTrackHover($isTrackHovered)
        }
        .frame(height: 20)
    }
}
