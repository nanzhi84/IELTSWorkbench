import IELTSData
import SwiftUI

struct ClipHeadwordBlock<ExtraActions: View, Trailing: View>: View {
    enum ActionsPlacement { case inline, trailing }
    private static var focalAxisHeight: CGFloat { 26 }

    let headword: String
    let phoneticState: ClipPhoneticLookupState
    @Binding var dictionaryLookupToken: Int
    let isPlayingAudio: Bool
    var isAudioDisabled = false
    var isAudioUnavailable = false
    let audioLabel, audioTooltip, lookupTooltip: String
    var phoneticTooltip: String? = nil
    let isControlsRevealed: Bool
    var actionsPlacement: ActionsPlacement = .trailing
    let onPlayAudio: () -> Void
    var onLookupDictionary: ((_ trigger: String) -> Void)? = nil
    @ViewBuilder let extraActions: () -> ExtraActions
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @State private var isPhoneticHovered = false

    private func triggerDictionaryLookup(trigger: String, controlId: String) {
        if let onLookupDictionary {
            onLookupDictionary(trigger)
        } else {
            var meta = obsEntityContext
            meta["trigger"] = trigger
            meta["term"] = headword
            let surface = obsScreen.isEmpty ? "clips.detail" : obsScreen
            let entityId = obsEntityContext["clip_id"] ?? headword
            (envRecorder ?? ObservabilityLifecycleBridge.shared.recorder)?.recordClick(
                controlId: controlId,
                surface: surface,
                entityType: obsEntityContext["clip_id"] != nil ? "study_clip" : "dictionary",
                entityId: entityId,
                meta: meta
            )
            dictionaryLookupToken &+= 1
        }
    }

    var body: some View {
        let controls = HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
            DSIconButton(
                isAudioUnavailable ? .volumeSlash : .volumeHigh, label: audioLabel, tooltip: audioTooltip,
                layout: .compactSlot, iconSize: .body, isAccented: isPlayingAudio, isDisabled: isAudioDisabled, action: onPlayAudio
            )
            .obsControlId("clips_headword_tts")
            .obsSkipAutoClick(true)
            DSIconButton(.book2, label: "查词", tooltip: lookupTooltip, layout: .compactSlot, iconSize: .body) {
                triggerDictionaryLookup(trigger: "dict_icon", controlId: "clips_headword_dict_icon")
            }
            .obsControlId("clips_headword_dict_icon")
            .obsSkipAutoClick(true)
            extraActions()
        }
        .frame(height: Self.focalAxisHeight, alignment: .center).fixedSize().intentReveal(isVisible: isControlsRevealed)

        HStack(alignment: .top, spacing: DS.Space.s3) {
            headwordAndPhonetic
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background { SystemDictionaryLookupAnchor(term: headword, triggerToken: $dictionaryLookupToken).allowsHitTesting(false) }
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
        if let ipa = phoneticState.ipaText, !ipa.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                    headwordText(singleLine: true)
                    phoneticButton(ipa: ipa)
                }
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    headwordText(singleLine: false)
                    phoneticButton(ipa: ipa)
                }
            }
        } else {
            headwordText(singleLine: false)
        }
    }

    private func headwordText(singleLine: Bool) -> some View {
        Text(headword).font(DS.Font.focal).foregroundStyle(DS.Color.ink)
            .lineSpacing(DS.Font.lineSpacingTitle).fixedSize(horizontal: singleLine, vertical: true).textSelection(.enabled)
    }

    private func phoneticButton(ipa: String) -> some View {
        DSPressableButton {
            triggerDictionaryLookup(trigger: "ipa_button", controlId: "clips_headword_ipa_dict")
        } label: { isPressed in
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isPhoneticHovered)
            Text(ipa).font(DS.Font.body)
                .foregroundStyle((isPhoneticHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                .lineLimit(1).fixedSize()
                .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s1, trailingOutset: DS.Space.s1, verticalOutset: DS.Space.s1)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isPhoneticHovered)
        }
        .obsControlId("clips_headword_ipa_dict")
        .obsSkipAutoClick(true)
        .dsTrackHover($isPhoneticHovered).help(phoneticTooltip ?? lookupTooltip).accessibilityLabel("音标 \(ipa)，点击查词")
    }
}

struct ClipContextSentenceRow: View {
    private static let readingAxisHeight: CGFloat = 23

    let isFullSentence: Bool
    let plainSentence: String
    var highlightedSentence = AttributedString()
    var showsAudioButton = false, isPlayingAudio = false, isAudioDisabled = false, isAudioUnavailable = false
    var audioLabel = "朗读原句", audioTooltip = "朗读原句"
    var isAudioRevealed = false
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
            .lineSpacing(DS.Font.lineSpacingReading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)

            if showsAudioButton {
                DSIconButton(
                    isAudioUnavailable ? .volumeSlash : .volumeHigh, label: audioLabel, tooltip: audioTooltip,
                    layout: .slot(width: DS.Space.iconFlushSlotWidth, height: Self.readingAxisHeight, hitSize: DS.Space.iconHitSize),
                    iconSize: .body, isAccented: isPlayingAudio, isDisabled: isAudioDisabled, action: onPlayAudio
                )
                .obsControlId("clips_sentence_tts")
                .obsSkipAutoClick(true)
                .intentReveal(isVisible: isAudioRevealed)
            }
        }
    }
}
