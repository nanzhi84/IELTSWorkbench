import AppKit
import Foundation
import SwiftUI

public enum ReviewFlatMarkdownStyle: Hashable, Sendable { case structured, flatBody }

public struct ReviewFlatMarkdownRun: Equatable, Hashable, Sendable {
    public let text: String
    public let isStrong: Bool
}

public struct ReviewFlatMarkdownLine: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let runs: [ReviewFlatMarkdownRun]

    @MainActor
    func makeNSAttributedString(style: ReviewFlatMarkdownStyle) -> NSAttributedString {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: DS.Font.nsBody, .foregroundColor: style == .flatBody ? DS.Color.nsInk : DS.Color.nsInkSecondary,
            .paragraphStyle: paragraph,
        ]
        let strongAttrs: [NSAttributedString.Key: Any] = [
            .font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk, .paragraphStyle: paragraph,
        ]
        let result = NSMutableAttributedString()
        for run in runs { result.append(NSAttributedString(string: run.text, attributes: run.isStrong ? strongAttrs : baseAttrs)) }
        return result
    }
}

public enum ReviewFlatMarkdownBlock: Equatable, Hashable, Sendable {
    case heading2([ReviewFlatMarkdownRun])
    case heading3([ReviewFlatMarkdownRun])
    case list([ReviewFlatMarkdownLine])
    case paragraph(ReviewFlatMarkdownLine)
}

public struct ReviewFlatMarkdownEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let block: ReviewFlatMarkdownBlock
}

public enum ReviewFlatMarkdownCache {
    private struct CacheKey: Hashable {
        let style: ReviewFlatMarkdownStyle
        let markdown: String
    }

    private static let cache = ReviewBoundedCache<CacheKey, [ReviewFlatMarkdownEntry]>(countLimit: 48)

    public static func cachedEntries(for markdown: String, style: ReviewFlatMarkdownStyle = .structured) -> [ReviewFlatMarkdownEntry]? {
        cache.value(forKey: CacheKey(style: style, markdown: markdown))
    }

    public static func entries(for markdown: String, style: ReviewFlatMarkdownStyle = .structured) -> [ReviewFlatMarkdownEntry] {
        cache.getOrInsert(CacheKey(style: style, markdown: markdown)) {
            var parsed: [ReviewFlatMarkdownEntry] = []
            var pendingList: [ReviewFlatMarkdownLine] = []
            var listIdx = 0
            var lineIdx = 0

            func flushList() {
                guard !pendingList.isEmpty else { return }
                parsed.append(.init(id: "md-list-\(listIdx)", block: .list(pendingList)))
                pendingList.removeAll(keepingCapacity: true)
                listIdx += 1
            }
            func appendParagraph(_ runs: [ReviewFlatMarkdownRun], idx: Int) {
                let id = "md-para-\(idx)"
                parsed.append(.init(id: id, block: .paragraph(.init(id: id, runs: runs))))
            }

            for rawSlice in markdown.split(whereSeparator: \.isNewline) {
                let line = rawSlice.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                    let runs = parseInlineRuns(String(line.dropFirst(2)))
                    if !runs.isEmpty { pendingList.append(.init(id: "md-item-\(lineIdx)", runs: runs)) }
                } else {
                    flushList()
                    let headingDrop = line.hasPrefix("### ") ? 4 : (line.hasPrefix("## ") ? 3 : (line.hasPrefix("# ") ? 2 : 0))
                    let runs = parseInlineRuns(headingDrop > 0 ? String(line.dropFirst(headingDrop)) : line)
                    if !runs.isEmpty {
                        if headingDrop == 0 || style == .flatBody {
                            appendParagraph(runs, idx: lineIdx)
                        } else {
                            let isH3 = headingDrop == 4
                            parsed.append(.init(
                                id: "md-\(isH3 ? "h3" : "h2")-\(lineIdx)", block: isH3 ? .heading3(runs) : .heading2(runs)
                            ))
                        }
                    }
                }
                lineIdx += 1
            }
            flushList()
            return parsed
        }
    }

    public static func hasInlineMarkdownSyntax(_ raw: String) -> Bool {
        raw.utf8.contains { [0x2A, 0x5F, 0x5B, 0x5D, 0x5C, 0x7E, 0x3C, 0x26].contains($0) }
    }

    private static func parseInlineRuns(_ raw: String) -> [ReviewFlatMarkdownRun] {
        let trimmed = (raw.contains("`") ? raw.replacingOccurrences(of: "`", with: "") : raw).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard hasInlineMarkdownSyntax(trimmed), let parsed = try? AttributedString(markdown: trimmed, options: opts) else {
            return [.init(text: trimmed, isStrong: false)]
        }
        var runs: [ReviewFlatMarkdownRun] = []
        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            guard !chunk.isEmpty else { continue }
            let isStrong = run.inlinePresentationIntent?.contains(.stronglyEmphasized) ?? false
            if let last = runs.last, last.isStrong == isStrong {
                runs[runs.count - 1] = .init(text: last.text + chunk, isStrong: isStrong)
            } else {
                runs.append(.init(text: chunk, isStrong: isStrong))
            }
        }
        return runs.isEmpty ? [.init(text: trimmed, isStrong: false)] : runs
    }
}

public struct ReviewFlatMarkdownView: View, Equatable {
    let markdown: String
    let style: ReviewFlatMarkdownStyle
    let preparsedEntries: [ReviewFlatMarkdownEntry]?
    let clip: ClippableTextContext?
    private let clippedMatcher: ClippedTextMatcher?

    init(
        markdown: String, style: ReviewFlatMarkdownStyle = .structured,
        preparsedEntries: [ReviewFlatMarkdownEntry]? = nil, clip: ClippableTextContext?
    ) {
        self.markdown = markdown
        self.style = style
        self.preparsedEntries = preparsedEntries
        self.clip = clip
        self.clippedMatcher = clip?.clippedMatcher
    }

    public static func == (lhs: ReviewFlatMarkdownView, rhs: ReviewFlatMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown && lhs.style == rhs.style && lhs.preparsedEntries == rhs.preparsedEntries
            && lhs.clippedMatcher === rhs.clippedMatcher && ReviewClipEquality.equal(lhs.clip, rhs.clip)
    }

    public var body: some View {
        let entries = preparsedEntries ?? ReviewFlatMarkdownCache.entries(for: markdown, style: style)
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                switch entry.block {
                case .heading3(let runs):
                    Text(runs.map(\.text).joined()).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                        .padding(.top, idx == 0 ? 0 : DS.Space.s2)
                case .heading2(let runs):
                    Text(runs.map(\.text).joined()).font(DS.Font.title).foregroundStyle(DS.Color.ink)
                        .padding(.top, idx == 0 ? 0 : DS.Space.s4)
                case .list(let items):
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(items) { item in lineView(item, wholeUnitMenuTitle: "整条").id(item.id) }
                    }
                    .padding(.leading, DS.Space.s6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                case .paragraph(let line):
                    lineView(line, wholeUnitMenuTitle: "整段").id(line.id)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func lineView(_ line: ReviewFlatMarkdownLine, wholeUnitMenuTitle: String) -> some View {
        let contentKey = AnyHashable(LineKey(id: line.id, style: style, runs: line.runs))
        if let clip {
            ReviewClipSelectableText(
                source: .lazyAttributed(contentKey, { line.makeNSAttributedString(style: style) }),
                wholeUnitMenuTitle: wholeUnitMenuTitle, clip: clip
            )
        } else {
            ClippableText(
                attributed: line.makeNSAttributedString(style: style), contentKey: contentKey, menuTitle: wholeUnitMenuTitle, clip: nil
            )
        }
    }

    private struct LineKey: Hashable, Sendable {
        let id: String
        let style: ReviewFlatMarkdownStyle
        let runs: [ReviewFlatMarkdownRun]
    }
}
