import AppKit
import SwiftUI

enum ReviewFlatMarkdownStyle: Hashable, Sendable { case structured, flatBody }

struct ReviewFlatMarkdownRun: Equatable, Hashable, Sendable {
    let text: String
    let isStrong: Bool
}

struct ReviewFlatMarkdownLine: Identifiable, Equatable, Hashable, Sendable {
    private struct AttributedCacheKey: Hashable {
        let style: ReviewFlatMarkdownStyle
        let appearance: String
        let runs: [ReviewFlatMarkdownRun]
    }

    private static let attributedCache = BoundedValueCache<AttributedCacheKey, NSAttributedString>(
        countLimit: 256, label: "ReviewFlatMarkdownAttributed"
    )

    let id: String
    let runs: [ReviewFlatMarkdownRun]

    @MainActor
    func makeNSAttributedString(style: ReviewFlatMarkdownStyle) -> NSAttributedString {
        let key = AttributedCacheKey(
            style: style, appearance: NSApp?.effectiveAppearance.name.rawValue ?? "", runs: runs
        )
        return Self.attributedCache.getOrInsert(key) {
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
            return NSAttributedString(attributedString: result)
        }
    }
}

enum ReviewFlatMarkdownBlock: Equatable, Hashable, Sendable {
    case heading2(String)
    case heading3(String)
    case list([ReviewFlatMarkdownLine])
    case paragraph(ReviewFlatMarkdownLine)
}

struct ReviewFlatMarkdownEntry: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let block: ReviewFlatMarkdownBlock
}

enum ReviewFlatMarkdownCache {
    private struct CacheKey: Hashable {
        let style: ReviewFlatMarkdownStyle
        let markdown: String
    }

    private static let cache = BoundedValueCache<CacheKey, [ReviewFlatMarkdownEntry]>(countLimit: 48)

    static func cachedEntries(for markdown: String, style: ReviewFlatMarkdownStyle = .structured) -> [ReviewFlatMarkdownEntry]? {
        cache.value(for: CacheKey(style: style, markdown: markdown))
    }

    static func entries(for markdown: String, style: ReviewFlatMarkdownStyle = .structured) -> [ReviewFlatMarkdownEntry] {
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
                            let id = "md-para-\(lineIdx)"
                            parsed.append(.init(id: id, block: .paragraph(.init(id: id, runs: runs))))
                        } else {
                            let isH3 = headingDrop == 4
                            let text = runs.map(\.text).joined()
                            parsed.append(.init(
                                id: "md-\(isH3 ? "h3" : "h2")-\(lineIdx)", block: isH3 ? .heading3(text) : .heading2(text)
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

    static func hasInlineMarkdownSyntax(_ raw: String) -> Bool {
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

struct ReviewFlatMarkdownView: View, Equatable {
    let markdown: String
    var style: ReviewFlatMarkdownStyle = .structured
    var preparsedEntries: [ReviewFlatMarkdownEntry]? = nil
    let clip: ClippableTextContext

    private var clippedMatcher: ClippedTextMatcher { clip.clippedMatcher }

    static func == (lhs: ReviewFlatMarkdownView, rhs: ReviewFlatMarkdownView) -> Bool {
        lhs.markdown == rhs.markdown && lhs.style == rhs.style && lhs.preparsedEntries == rhs.preparsedEntries
            && lhs.clippedMatcher === rhs.clippedMatcher && lhs.clip.isStructurallyEqual(to: rhs.clip)
    }

    var body: some View {
        let entries = preparsedEntries ?? ReviewFlatMarkdownCache.entries(for: markdown, style: style)
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                switch entry.block {
                case .heading3(let title):
                    Text(title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).padding(.top, idx == 0 ? 0 : DS.Space.s2)
                case .heading2(let title):
                    Text(title).font(DS.Font.title).foregroundStyle(DS.Color.ink).padding(.top, idx == 0 ? 0 : DS.Space.s4)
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

    private func lineView(_ line: ReviewFlatMarkdownLine, wholeUnitMenuTitle: String) -> some View {
        let contentKey = AnyHashable(LineKey(id: line.id, style: style, runs: line.runs))
        return ClippableText(
            contentKey: contentKey, lazyAttributed: { line.makeNSAttributedString(style: style) },
            menuTitle: wholeUnitMenuTitle, clip: clip
        )
    }

    private struct LineKey: Hashable, Sendable {
        let id: String
        let style: ReviewFlatMarkdownStyle
        let runs: [ReviewFlatMarkdownRun]
    }
}
