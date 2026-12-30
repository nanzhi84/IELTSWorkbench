import AppKit
import SwiftUI

public typealias ClippableTextContext = ReviewQuestionClipContext

public struct ClippableText: View {
    public enum Style: Hashable, Sendable {
        case body, bodyStrong, reading, readingStrong
        var fonts: (ns: NSFont, lineSpacing: CGFloat) {
            switch self {
            case .body: (DS.Font.nsBody, DS.Font.lineSpacingBodyMultiline)
            case .bodyStrong: (DS.Font.nsBodyStrong, DS.Font.lineSpacingBodyMultiline)
            case .reading: (DS.Font.nsReading, DS.Font.lineSpacingReading)
            case .readingStrong: (DS.Font.nsReadingStrong, DS.Font.lineSpacingReading)
            }
        }
    }

    public enum Tone: Hashable, Sendable {
        case ink, secondary, accent
        var colors: (swiftUI: Color, ns: NSColor) {
            switch self {
            case .ink: (DS.Color.ink, DS.Color.nsInk)
            case .secondary: (DS.Color.inkSecondary, DS.Color.nsInkSecondary)
            case .accent: (DS.Color.accent, DS.Color.nsAccent)
            }
        }
    }

    private enum Content {
        case plain(String, Style, Tone, DS.TextMark?)
        case attributed(NSAttributedString, AnyHashable)
        case lazyAttributed(AnyHashable, () -> NSAttributedString)
    }

    private let content: Content
    private let maxLines: Int?
    private let clippableTargets: [ReviewClippableTarget]
    private let menuTitle: String
    private let sentenceMenuTitle: String
    private let fillsWidth: Bool
    private let clip: ClippableTextContext
    private let onTap: (() -> Void)?

    public var body: some View {
        let (source, key): (ReviewSelectableTextView.ContentSource, AnyHashable) = {
            switch content {
            case .plain(let text, let style, let tone, let mark):
                let spec = ReviewSelectableTextView.PlainTextSpec(
                    text: text, font: style.fonts.ns, color: tone.colors.ns,
                    lineSpacingTenths: Int((style.fonts.lineSpacing * 10).rounded()), mark: mark
                )
                return (.plain(spec), AnyHashable(spec))
            case .attributed(let attributed, let contentKey):
                return (.attributed(attributed), contentKey)
            case .lazyAttributed(let contentKey, let builder):
                return (.lazyAttributed(builder), contentKey)
            }
        }()
        let selectable = ReviewSelectableTextView(
            contentSource: source, contentKey: key, maximumNumberOfLines: maxLines,
            clippableTargets: clippableTargets, clippedTexts: clip.clippedTexts,
            wholeUnitMenuTitle: menuTitle, sentenceMenuTitle: sentenceMenuTitle,
            fillsProposedWidth: fillsWidth, overlayAnchorRef: clip.overlayAnchorRef,
            selectionCoordinator: clip.selectionCoordinator, onTap: onTap, onClipSelection: clip.onClipSelection,
            onQuickClip: clip.onQuickClip, onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
        )
        if fillsWidth { selectable.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading) } else { selectable }
    }
}

extension ClippableText {
    init(
        _ text: String, style: Style = .body, tone: Tone = .ink, mark: DS.TextMark? = nil,
        maxLines: Int? = nil, clippableTargets: [ReviewClippableTarget] = [], menuTitle: String = "整段",
        sentenceMenuTitle: String = "所在原句", fillsWidth: Bool = true,
        clip: ClippableTextContext, onTap: (() -> Void)? = nil
    ) {
        self.init(
            content: .plain(text, style, tone, mark), maxLines: maxLines, clippableTargets: clippableTargets,
            menuTitle: menuTitle, sentenceMenuTitle: sentenceMenuTitle, fillsWidth: fillsWidth, clip: clip, onTap: onTap
        )
    }

    init(
        attributed: NSAttributedString, contentKey: AnyHashable, maxLines: Int? = nil,
        menuTitle: String = "整段", fillsWidth: Bool = true,
        clip: ClippableTextContext, onTap: (() -> Void)? = nil
    ) {
        self.init(
            content: .attributed(attributed, contentKey), maxLines: maxLines, clippableTargets: [],
            menuTitle: menuTitle, sentenceMenuTitle: "所在原句", fillsWidth: fillsWidth, clip: clip, onTap: onTap
        )
    }

    public init(
        contentKey: AnyHashable, lazyAttributed: @escaping () -> NSAttributedString,
        menuTitle: String = "整段", sentenceMenuTitle: String = "所在原句",
        clip: ClippableTextContext, onTap: (() -> Void)? = nil
    ) {
        self.init(
            content: .lazyAttributed(contentKey, lazyAttributed), maxLines: nil, clippableTargets: [],
            menuTitle: menuTitle, sentenceMenuTitle: sentenceMenuTitle, fillsWidth: true, clip: clip, onTap: onTap
        )
    }
}
