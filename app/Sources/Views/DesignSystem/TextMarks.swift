import AppKit
import SwiftUI

public extension DS {
    enum TextMark: Hashable, Sendable {
        case deleted, saved, guessed
        case paraphrase(active: Bool)

        public func nsAttributes() -> [NSAttributedString.Key: Any] {
            switch self {
            case .deleted:
                [
                    .foregroundColor: DS.Color.nsInkSecondary,
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: DS.Color.nsInkSecondary,
                ]
            case .saved:
                [.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: DS.Color.nsAccent]
            case .paraphrase(let active):
                [
                    .underlineStyle: NSUnderlineStyle([.single, .patternDot]).rawValue,
                    .underlineColor: active ? DS.Color.nsAccent : DS.Color.nsInkSecondary,
                ]
            case .guessed:
                [.underlineStyle: NSUnderlineStyle([.single, .patternDash]).rawValue, .underlineColor: DS.Color.nsInkSecondary]
            }
        }

        private var container: AttributeContainer {
            var c = AttributeContainer()
            switch self {
            case .deleted:
                c.foregroundColor = DS.Color.inkSecondary
                c.strikethroughStyle = Text.LineStyle(pattern: .solid, color: DS.Color.inkSecondary)
            case .saved: c.underlineStyle = Text.LineStyle(pattern: .solid, color: DS.Color.accent)
            case .paraphrase(let active):
                c.underlineStyle = Text.LineStyle(pattern: .dot, color: active ? DS.Color.accent : DS.Color.inkSecondary)
            case .guessed: c.underlineStyle = Text.LineStyle(pattern: .dash, color: DS.Color.inkSecondary)
            }
            return c
        }

        public func apply(to attributed: inout AttributedString) { attributed.mergeAttributes(container) }
        public func apply(to substring: inout AttributedSubstring) { substring.mergeAttributes(container) }

        public static func clearUnderlineAttributes(in storage: NSMutableAttributedString, range: NSRange) {
            storage.removeAttribute(.underlineStyle, range: range)
            storage.removeAttribute(.underlineColor, range: range)
        }
    }
}

public extension Text {
    func textMark(_ mark: DS.TextMark) -> Text {
        switch mark {
        case .deleted: foregroundStyle(DS.Color.inkSecondary).strikethrough(true, color: DS.Color.inkSecondary)
        case .saved: underline(true, pattern: .solid, color: DS.Color.accent)
        case .paraphrase(let active): underline(true, pattern: .dot, color: active ? DS.Color.accent : DS.Color.inkSecondary)
        case .guessed: underline(true, pattern: .dash, color: DS.Color.inkSecondary)
        }
    }
}
