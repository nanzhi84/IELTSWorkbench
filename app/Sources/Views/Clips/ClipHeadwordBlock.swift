import SwiftUI

/// Shared headword + baseline IPA + dictionary lookup anchor + intent-revealed audio/lookup controls.
struct ClipHeadwordBlock<ExtraActions: View, Trailing: View>: View {
    enum ActionsPlacement { case inline, trailing }
    private static var focalAxisHeight: CGFloat { 26 }

    let headword: String
    let phoneticIPA: String?
    @Binding var dictionaryLookupToken: Int
    let isPlayingAudio: Bool
    var isAudioDisabled: Bool = false
    let audioLabel: String
    let audioTooltip: String
    let lookupTooltip: String
    let isControlsRevealed: Bool
    var actionsPlacement: ActionsPlacement = .trailing
    let onPlayAudio: () -> Void
    @ViewBuilder let extraActions: () -> ExtraActions
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPhoneticHovered = false

    var body: some View {
        let controls = HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
            DSIconButton(
                .volumeHigh, label: audioLabel, tooltip: audioTooltip, layout: .compactSlot, iconSize: .body,
                isAccented: isPlayingAudio, isDisabled: isAudioDisabled, action: onPlayAudio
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
            if actionsPlacement == .inline {
                controls
                Spacer(minLength: DS.Space.s4)
                trailing().frame(height: Self.focalAxisHeight, alignment: .center)
            } else {
                Spacer(minLength: DS.Space.s2)
                controls
            }
        }
    }

    private var headwordAndPhonetic: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
            Text(headword)
                .font(DS.Font.focal)
                .foregroundStyle(DS.Color.ink)
                .lineSpacing(DS.Font.lineSpacingTitle)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .background(
                    SystemDictionaryLookupAnchor(term: headword, triggerToken: $dictionaryLookupToken)
                        .allowsHitTesting(false)
                )

            if let phoneticIPA, !phoneticIPA.isEmpty {
                DSPressableButton { dictionaryLookupToken &+= 1 } label: { isPressed in
                    let fill = dsInteractiveFill(
                        isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isPhoneticHovered
                    )
                    Text(phoneticIPA)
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
                .help(lookupTooltip)
                .accessibilityLabel("音标 \(phoneticIPA)")
            }
        }
    }
}

/// Shared reading-scale context sentence row with O(1) highlight + intent-revealed sentence audio trigger.
struct ClipContextSentenceRow: View {
    private static let readingAxisHeight: CGFloat = 23

    let isFullSentence: Bool
    let plainSentence: String
    var highlightedSentence: AttributedString = AttributedString()
    var showsAudioButton: Bool = false
    var isPlayingAudio: Bool = false
    var isAudioDisabled: Bool = false
    var audioLabel: String = "朗读原句"
    var audioTooltip: String = "朗读原句"
    var isAudioRevealed: Bool = false
    var onPlayAudio: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.s3) {
            Group {
                if isFullSentence { Text(plainSentence).font(DS.Font.reading).foregroundStyle(DS.Color.ink) }
                else { Text(highlightedSentence) }
            }
            .lineSpacing(DS.Font.lineSpacingReading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)

            if showsAudioButton {
                DSIconButton(
                    .volumeHigh, label: audioLabel, tooltip: audioTooltip,
                    layout: .slot(
                        width: DS.Space.iconFlushSlotWidth, height: Self.readingAxisHeight, hitSize: DS.Space.iconHitSize
                    ),
                    iconSize: .body, isAccented: isPlayingAudio, isDisabled: isAudioDisabled, action: onPlayAudio
                )
                .intentReveal(isVisible: isAudioRevealed)
            }
        }
    }
}
