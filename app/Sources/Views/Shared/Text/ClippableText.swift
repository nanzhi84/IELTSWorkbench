import AppKit
import SwiftUI

public typealias ClippableTextContext = ReviewQuestionClipContext

public struct ClippableText: View {
    public enum Style: Hashable, Sendable {
        case body, bodyStrong, reading, readingStrong
        var fonts: (swiftUI: Font, ns: NSFont, lineSpacing: CGFloat) {
            switch self {
            case .body: return (DS.Font.body, DS.Font.nsBody, DS.Font.lineSpacingBodyMultiline)
            case .bodyStrong: return (DS.Font.bodyStrong, DS.Font.nsBodyStrong, DS.Font.lineSpacingBodyMultiline)
            case .reading: return (DS.Font.reading, DS.Font.nsReading, DS.Font.lineSpacingReading)
            case .readingStrong: return (DS.Font.readingStrong, DS.Font.nsReadingStrong, DS.Font.lineSpacingReading)
            }
        }
    }

    public enum Tone: Hashable, Sendable {
        case ink, secondary, accent
        var colors: (swiftUI: Color, ns: NSColor) {
            switch self {
            case .ink: return (DS.Color.ink, DS.Color.nsInk)
            case .secondary: return (DS.Color.inkSecondary, DS.Color.nsInkSecondary)
            case .accent: return (DS.Color.accent, DS.Color.nsAccent)
            }
        }
    }

    private enum Content {
        case plain(String, Style, Tone, DS.TextMark?)
        case attributed(NSAttributedString, AnyHashable)
    }

    private let content: Content
    private let maxLines: Int?
    private let menuTitle: String
    private let fillsWidth: Bool
    private let clip: ClippableTextContext?
    private let onTap: (() -> Void)?

    public var body: some View {
        if let clip { selectableBody(clip: clip) } else { fallbackBody }
    }

    @ViewBuilder
    private func selectableBody(clip: ClippableTextContext) -> some View {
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
            }
        }()
        let selectable = ReviewSelectableTextView(
            contentSource: source, contentKey: key, maximumNumberOfLines: maxLines, clippedTexts: clip.clippedTexts,
            wholeUnitMenuTitle: menuTitle, fillsProposedWidth: fillsWidth, overlayAnchorRef: clip.overlayAnchorRef,
            selectionCoordinator: clip.selectionCoordinator, onTap: onTap, onClipSelection: clip.onClipSelection,
            onQuickClip: clip.onQuickClip, onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
        )
        if fillsWidth { selectable.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading) } else { selectable }
    }

    @ViewBuilder
    private var fallbackBody: some View {
        let (textView, lineSpacing): (Text, CGFloat) = {
            switch content {
            case .plain(let text, let style, let tone, let mark):
                let base = Text(text).font(style.fonts.swiftUI).foregroundStyle(tone.colors.swiftUI)
                return (mark.map { base.textMark($0) } ?? base, style.fonts.lineSpacing)
            case .attributed(let attributed, _):
                let swiftUIAttr = (try? AttributedString(attributed, including: \.appKit)) ?? AttributedString(attributed.string)
                let para = attributed.length > 0
                    ? attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
                return (Text(swiftUIAttr), para?.lineSpacing ?? DS.Font.lineSpacingBodyMultiline)
            }
        }()
        let formatted = textView.lineSpacing(lineSpacing).multilineTextAlignment(.leading)
            .lineLimit(maxLines).truncationMode(.tail).textSelection(.enabled)
        let vSized = Group { if maxLines == nil { formatted.fixedSize(horizontal: false, vertical: true) } else { formatted } }
        let wFramed = Group { if fillsWidth { vSized.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading) } else { vSized } }
        if let onTap { wFramed.contentShape(Rectangle()).onTapGesture(perform: onTap) } else { wFramed }
    }
}

extension ClippableText {
    init(
        _ text: String, style: Style = .body, tone: Tone = .ink, mark: DS.TextMark? = nil,
        maxLines: Int? = nil, menuTitle: String = "整段", fillsWidth: Bool = true,
        clip: ClippableTextContext?, onTap: (() -> Void)? = nil
    ) {
        self.init(
            content: .plain(text, style, tone, mark), maxLines: maxLines,
            menuTitle: menuTitle, fillsWidth: fillsWidth, clip: clip, onTap: onTap
        )
    }

    init(
        attributed: NSAttributedString, contentKey: AnyHashable, maxLines: Int? = nil,
        menuTitle: String = "整段", fillsWidth: Bool = true,
        clip: ClippableTextContext?, onTap: (() -> Void)? = nil
    ) {
        self.init(
            content: .attributed(attributed, contentKey), maxLines: maxLines,
            menuTitle: menuTitle, fillsWidth: fillsWidth, clip: clip, onTap: onTap
        )
    }
}
