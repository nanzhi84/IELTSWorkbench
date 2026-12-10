import SwiftUI

public struct InlineAudioTrigger: View {
    public enum Size: Hashable, Sendable { case regular, compact }
    public enum Label: Equatable, Sendable { case timestamp(Double) }

    private enum LabelSource {
        case staticLabel(Label)
        case liveClock(AudioPlaybackWholeSecondState, Double?)
    }

    private let labelSource: LabelSource
    private let size: Size
    private let icon: ReiconName
    private let isReady: Bool
    private let isPlaying: Bool
    private let help: String
    private let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var staticDisplayText: String? {
        switch labelSource {
        case .staticLabel(.timestamp(let s)): AudioPlayerFormatting.formatTime(s)
        case .liveClock(_, let tot): tot.flatMap { ($0.isFinite && $0 > 0) ? AudioPlayerFormatting.formatTime($0) : nil }
        }
    }

    public var body: some View {
        let isCompact = size == .compact
        let isLive: Bool = if case .liveClock = labelSource { isPlaying } else { false }
        let inset = (staticDisplayText != nil || isLive) ? DS.Space.s2 : DS.Space.s1
        let hOutset: CGFloat = isCompact ? inset : 0

        DSPressableButton(action: action) { isPressed in
            let fg: Color = !isReady
                ? DS.Color.inkSecondary
                : (isPlaying ? DS.Color.accent : ((isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary))
            let fill = dsInteractiveFill(isDisabled: !isReady, isPressed: isPressed, isActive: false, isHovered: isHovered)

            HStack(alignment: .center, spacing: DS.Space.s1) {
                Reicon(isPlaying ? .pause3 : icon, size: .inline, color: fg)
                if case .liveClock(let wholeSecondState, _) = labelSource, isPlaying {
                    InlineAudioLiveElapsedLeaf(wholeSecondState: wholeSecondState, foregroundColor: fg)
                } else if let text = staticDisplayText {
                    Text(text).font(DS.Font.bodyTabular).foregroundStyle(fg).lineLimit(1)
                }
            }
            .padding(.horizontal, isCompact ? 0 : inset)
            .frame(height: isCompact ? DS.Font.lh20 : DS.Space.buttonHeight)
            .dsFlushRailPill(
                fill: fill, leadingOutset: hOutset, trailingOutset: hOutset,
                verticalOutset: isCompact ? DS.Space.s1 : 0
            )
            .dsHoverOpacity(isDisabled: !isReady, isHovered: isHovered, reduceMotion: reduceMotion)
        }
        .dsInteractiveControl(
            isDisabled: !isReady, isHovered: $isHovered,
            label: help.isEmpty ? (staticDisplayText ?? "播放音频") : help, tooltip: help
        )
        .fixedSize()
    }
}

extension InlineAudioTrigger {
    init(
        label: Label, size: Size = .regular, icon: ReiconName = .play3,
        isReady: Bool, isPlaying: Bool = false, help: String, action: @escaping () -> Void
    ) {
        self.init(
            labelSource: .staticLabel(label), size: size, icon: icon,
            isReady: isReady, isPlaying: isPlaying, help: help, action: action
        )
    }

    init(
        wholeSecondState: AudioPlaybackWholeSecondState, totalDuration: Double?, size: Size = .compact,
        icon: ReiconName = .volumeHigh, isReady: Bool, isPlaying: Bool = false, help: String, action: @escaping () -> Void
    ) {
        self.init(
            labelSource: .liveClock(wholeSecondState, totalDuration), size: size, icon: icon,
            isReady: isReady, isPlaying: isPlaying, help: help, action: action
        )
    }
}

private struct InlineAudioLiveElapsedLeaf: View {
    @ObservedObject var wholeSecondState: AudioPlaybackWholeSecondState
    let foregroundColor: Color
    var body: some View {
        Text(AudioPlayerFormatting.formatWholeSeconds(wholeSecondState.displayedSecond))
            .font(DS.Font.bodyTabular).foregroundStyle(foregroundColor).lineLimit(1)
    }
}
