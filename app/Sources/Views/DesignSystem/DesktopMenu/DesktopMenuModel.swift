import AppKit
import Foundation
import SwiftUI

public enum DesktopMenuNode: Identifiable {
    case item(
        id: String, title: String, trailingText: String? = nil,
        isSelected: Bool = false, isDisabled: Bool = false, action: () -> Void
    )
    case toggle(
        id: String, title: String, isOn: Bool, trailingText: String? = nil,
        isDisabled: Bool = false, action: () -> Void
    )
    case submenu(
        id: String, title: String, trailingText: String? = nil,
        isSelected: Bool = false, preservesSingleChild: Bool = false, children: [DesktopMenuNode]
    )
    case group(id: String, items: [DesktopMenuNode])

    public var id: String {
        switch self {
        case .item(let id, _, _, _, _, _), .toggle(let id, _, _, _, _, _),
             .submenu(let id, _, _, _, _, _), .group(let id, _): return id
        }
    }
}

public enum DesktopMenuAlignment: Sendable { case leading, trailing }

internal enum DesktopMenuBuilder {
    static func autoFlattened(_ nodes: [DesktopMenuNode]) -> [DesktopMenuNode] {
        nodes.compactMap { node in
            switch node {
            case .group(let id, let items):
                let flat = autoFlattened(items)
                return flat.isEmpty ? nil : .group(id: id, items: flat)
            case .submenu(let id, let title, let trailing, let sel, let preserve, let children):
                let flat = autoFlattened(children)
                let unwrapped = unwrapSingleGroup(flat)
                if unwrapped.isEmpty { return nil }
                if unwrapped.count == 1 && !preserve { return unwrapped[0] }
                return .submenu(
                    id: id, title: title, trailingText: trailing,
                    isSelected: sel, preservesSingleChild: preserve, children: flat
                )
            case .item, .toggle: return node
            }
        }
    }

    private static func unwrapSingleGroup(_ nodes: [DesktopMenuNode]) -> [DesktopMenuNode] {
        guard nodes.count == 1, case .group(_, let items) = nodes[0] else { return nodes }
        return unwrapSingleGroup(items)
    }
}

internal struct DesktopMenuRowModel: Identifiable {
    enum Kind {
        case action(() -> Void)
        case submenu([DesktopMenuNode])
    }

    let id: String
    let title: String
    let flatIndex: Int
    let trailingText: String?
    let isChecked: Bool
    let isDisabled: Bool
    let kind: Kind

    var submenuChildren: [DesktopMenuNode]? { if case .submenu(let c) = kind { return c } else { return nil } }
    var hasSubmenu: Bool { submenuChildren != nil }
}

internal struct DesktopMenuLevelModel {
    static let outerPadding: CGFloat = DS.Space.s2
    static let rowHeight: CGFloat = DS.Space.menuRowHeight
    static let rowHorizontalPadding: CGFloat = DS.Space.s3
    static let groupGap: CGFloat = DS.Space.s2
    static let checkGutterWidth: CGFloat = DS.Space.s4

    let groups: [[DesktopMenuRowModel]]
    let flatRows: [DesktopMenuRowModel]
    let needsCheckGutter: Bool
    let isScrollable: Bool
    let width: CGFloat
    let panelHeight: CGFloat
    let rowTopOffsets: [CGFloat]

    init(nodes: [DesktopMenuNode]) {
        var builtGroups: [[DesktopMenuRowModel]] = []
        var flat: [DesktopMenuRowModel] = []
        var anyCheck = false

        for groupNodes in Self.normalizeToGroups(nodes) {
            var rows: [DesktopMenuRowModel] = []
            for node in groupNodes {
                let s: (String, String, String?, Bool, Bool, DesktopMenuRowModel.Kind)
                switch node {
                case .item(let id, let title, let tr, let sel, let dis, let act): s = (id, title, tr, sel, dis, .action(act))
                case .toggle(let id, let title, let on, let tr, let dis, let act):
                    anyCheck = true
                    s = (id, title, tr, on, dis, .action(act))
                case .submenu(let id, let title, let tr, let sel, _, let ch): s = (id, title, tr, sel, false, .submenu(ch))
                case .group: continue
                }
                anyCheck = anyCheck || s.3
                let row = DesktopMenuRowModel(
                    id: s.0, title: s.1, flatIndex: flat.count, trailingText: s.2,
                    isChecked: s.3, isDisabled: s.4, kind: s.5
                )
                rows.append(row)
                flat.append(row)
            }
            if !rows.isEmpty { builtGroups.append(rows) }
        }

        var offsets: [CGFloat] = []
        offsets.reserveCapacity(flat.count)
        var y = Self.outerPadding
        for (gIdx, group) in builtGroups.enumerated() {
            if gIdx > 0 { y += Self.groupGap }
            for _ in group {
                offsets.append(y)
                y += Self.rowHeight
            }
        }
        let totalHeight = max(Self.outerPadding * 2 + Self.rowHeight, y + Self.outerPadding)
        self.groups = builtGroups
        self.flatRows = flat
        self.needsCheckGutter = anyCheck
        self.rowTopOffsets = offsets
        self.isScrollable = totalHeight > 480
        self.panelHeight = min(totalHeight, 480)
        self.width = Self.computeWidth(rows: flat, hasCheckGutter: anyCheck)
    }

    func rowScreenRect(at flatIndex: Int, in panelFrame: CGRect, scrollOffsetY: CGFloat = 0) -> CGRect {
        guard flatIndex >= 0 && flatIndex < rowTopOffsets.count else { return .zero }
        let topY = panelFrame.maxY - (rowTopOffsets[flatIndex] - scrollOffsetY)
        return CGRect(
            x: panelFrame.minX + Self.outerPadding, y: topY - Self.rowHeight,
            width: panelFrame.width - Self.outerPadding * 2, height: Self.rowHeight
        )
    }

    func rowIndex(atScreenPoint point: CGPoint, in panelFrame: CGRect, scrollOffsetY: CGFloat = 0) -> Int? {
        guard panelFrame.contains(point) else { return nil }
        let y = (panelFrame.maxY - point.y) + scrollOffsetY
        return rowTopOffsets.indices.first { y >= rowTopOffsets[$0] && y < rowTopOffsets[$0] + Self.rowHeight }
    }

    private static func normalizeToGroups(_ nodes: [DesktopMenuNode]) -> [[DesktopMenuNode]] {
        var result: [[DesktopMenuNode]] = []
        var loose: [DesktopMenuNode] = []
        for node in nodes {
            if case .group(_, let items) = node {
                if !loose.isEmpty {
                    result.append(loose)
                    loose.removeAll()
                }
                result.append(contentsOf: normalizeToGroups(items))
            } else { loose.append(node) }
        }
        if !loose.isEmpty { result.append(loose) }
        return result
    }

    private static func computeWidth(rows: [DesktopMenuRowModel], hasCheckGutter: Bool) -> CGFloat {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody]
        let trailAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody(tabular: true)]
        let chevronW = Reicon.OpticalSize.chevron.frameSize
        let base = outerPadding * 2 + rowHorizontalPadding * 2 + (hasCheckGutter ? checkGutterWidth + DS.Space.s1 : 0)
        let widest = rows.reduce(CGFloat(200)) { acc, row in
            var w = base + ceil((row.title as NSString).size(withAttributes: titleAttrs).width)
            if let trailing = row.trailingText, !trailing.isEmpty {
                w += DS.Space.s4 + ceil((trailing as NSString).size(withAttributes: trailAttrs).width)
                if row.hasSubmenu { w += DS.Space.s1 + chevronW }
            } else if row.hasSubmenu { w += DS.Space.s3 + chevronW }
            return max(acc, w)
        }
        return min(320, max(200, ceil(widest / 4.0) * 4.0))
    }
}
