import SwiftUI

struct ClipHeadwordBlock<ExtraActions: View, Trailing: View>: View {
    enum ActionsPlacement { case inline, trailing }
    private static var focalAxisHeight: CGFloat { 26 }

    let headword: String
    let phoneticState: ClipPhoneticLookupState
    @Binding var dictionaryLookupToken: Int
    let isPlayingAudio: Bool
    var isAudioDisabled: Bool = false
    var isAudioUnavailable: Bool = false
    let audioLabel: String
    let audioTooltip: String
    let lookupTooltip: String
    var phoneticTooltip: String? = nil
    let isControlsRevealed: Bool
    var actionsPlacement: ActionsPlacement = .trailing
    let onPlayAudio: () -> Void
    @ViewBuilder let extraActions: () -> ExtraActions
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPhoneticHovered = false

    private var resolvedPhoneticIPA: String? {
        phoneticState.ipaText
    }

    var body: some View {
        let controls = HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
            DSIconButton(
                isAudioUnavailable ? .volumeSlash : .volumeHigh,
                label: audioLabel,
                tooltip: audioTooltip,
                layout: .compactSlot,
                iconSize: .body,
                isAccented: isPlayingAudio,
                isDisabled: isAudioDisabled,
                action: onPlayAudio
            )
            DSIconButton(.book2, label: "查词", tooltip: lookupTooltip, layout: .compactSlot, iconSize: .body) {
                dictionaryLookupToken &+= 1
            }
            extraActions()
        }
        .frame(height: Self.focalAxisHeight, alignment: .center)
        .fixedSize()
        .intentReveal(isVisible: isControlsRevealed)

        HStack(alignment: .top, spacing: DS.Space.s3) {
            headwordAndPhonetic
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background(
                    SystemDictionaryLookupAnchor(term: headword, triggerToken: $dictionaryLookupToken)
                        .allowsHitTesting(false)
                )
            if actionsPlacement == .inline {
                HStack(alignment: .center, spacing: DS.Space.s4) {
                    controls
                    trailing().frame(height: Self.focalAxisHeight, alignment: .center)
                }
                .fixedSize()
            } else {
                controls
            }
        }
    }

    @ViewBuilder
    private var headwordAndPhonetic: some View {
        if let ipa = resolvedPhoneticIPA, !ipa.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                    headwordText(singleLineCandidate: true)
                    phoneticButton(ipa: ipa)
                }
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    headwordText(singleLineCandidate: false)
                    phoneticButton(ipa: ipa)
                }
            }
        } else {
            headwordText(singleLineCandidate: false)
        }
    }

    private func headwordText(singleLineCandidate: Bool) -> some View {
        Text(headword)
            .font(DS.Font.focal)
            .foregroundStyle(DS.Color.ink)
            .lineSpacing(DS.Font.lineSpacingTitle)
            .fixedSize(horizontal: singleLineCandidate, vertical: true)
            .textSelection(.enabled)
    }

    private func phoneticButton(ipa: String) -> some View {
        DSPressableButton { dictionaryLookupToken &+= 1 } label: { isPressed in
            let fill = dsInteractiveFill(
                isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isPhoneticHovered
            )
            Text(ipa)
                .font(DS.Font.body)
                .foregroundStyle((isPhoneticHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                .lineLimit(1)
                .fixedSize()
                .dsFlushRailPill(
                    fill: fill, leadingOutset: DS.Space.s1, trailingOutset: DS.Space.s1, verticalOutset: DS.Space.s1
                )
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isPhoneticHovered)
        }
        .dsTrackHover($isPhoneticHovered)
        .help(phoneticTooltip ?? lookupTooltip)
        .accessibilityLabel("音标 \(ipa)，点击查词")
    }
}

struct ClipContextSentenceRow: View {
    private static let readingAxisHeight: CGFloat = 23

    let isFullSentence: Bool
    let plainSentence: String
    var highlightedSentence: AttributedString = AttributedString()
    var showsAudioButton: Bool = false
    var isPlayingAudio: Bool = false
    var isAudioDisabled: Bool = false
    var isAudioUnavailable: Bool = false
    var audioLabel: String = "朗读原句"
    var audioTooltip: String = "朗读原句"
    var isAudioRevealed: Bool = false
    var onPlayAudio: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.s3) {
            Group {
                if isFullSentence || highlightedSentence.characters.isEmpty {
                    Text(plainSentence).font(DS.Font.reading).foregroundStyle(DS.Color.ink)
                } else {
                    Text(highlightedSentence)
                }
            }
            .lineSpacing(DS.Font.lineSpacingReading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)

            if showsAudioButton {
                DSIconButton(
                    isAudioUnavailable ? .volumeSlash : .volumeHigh,
                    label: audioLabel,
                    tooltip: audioTooltip,
                    layout: .slot(
                        width: DS.Space.iconFlushSlotWidth, height: Self.readingAxisHeight, hitSize: DS.Space.iconHitSize
                    ),
                    iconSize: .body,
                    isAccented: isPlayingAudio,
                    isDisabled: isAudioDisabled,
                    action: onPlayAudio
                )
                .intentReveal(isVisible: isAudioRevealed)
            }
        }
    }
}
