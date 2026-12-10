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
    private let flushRail: DSFlushRail
    private let isReady: Bool
    private let isPlaying: Bool
    private let help: String
    private let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var staticDisplayText: String? {
        switch labelSource {
        case .staticLabel(.timestamp(let s)): return AudioPlayerFormatting.formatTime(s)
        case .liveClock(_, let tot): return tot.flatMap { ($0.isFinite && $0 > 0) ? AudioPlayerFormatting.formatTime($0) : nil }
        }
    }

    public var body: some View {
        let isLive: Bool = { if case .liveClock = labelSource { return isPlaying } else { return false } }()
        let inset = (staticDisplayText != nil || isLive) ? DS.Space.s2 : DS.Space.s1
        let vOutset: CGFloat = size == .compact ? DS.Space.s1 : 0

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
            .padding(.leading, flushRail.isLeadingFlush ? 0 : inset)
            .padding(.trailing, flushRail.isTrailingFlush ? 0 : inset)
            .frame(height: size == .compact ? DS.Font.lh20 : DS.Space.buttonHeight)
            .dsFlushRailPill(
                fill: fill, leadingOutset: flushRail.isLeadingFlush ? inset : 0,
                trailingOutset: flushRail.isTrailingFlush ? inset : 0, verticalOutset: vOutset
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
        label: Label, size: Size = .regular, icon: ReiconName = .play3, flushRail: DSFlushRail? = nil,
        isReady: Bool, isPlaying: Bool = false, help: String, action: @escaping () -> Void
    ) {
        self.init(
            labelSource: .staticLabel(label), size: size, icon: icon,
            flushRail: flushRail ?? (size == .compact ? .horizontal : .none),
            isReady: isReady, isPlaying: isPlaying, help: help, action: action
        )
    }

    init(
        wholeSecondState: AudioPlaybackWholeSecondState, totalDuration: Double?, size: Size = .compact,
        icon: ReiconName = .volumeHigh, flushRail: DSFlushRail? = nil, isReady: Bool,
        isPlaying: Bool = false, help: String, action: @escaping () -> Void
    ) {
        self.init(
            labelSource: .liveClock(wholeSecondState, totalDuration),
            size: size, icon: icon, flushRail: flushRail ?? (size == .compact ? .horizontal : .none),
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
