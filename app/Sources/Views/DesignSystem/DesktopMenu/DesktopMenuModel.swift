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

public struct DesktopMenuRowModel: Identifiable {
    public enum Kind {
        case action(() -> Void)
        case submenu([DesktopMenuNode])
    }

    public let id: String
    public let title: String
    public let flatIndex: Int
    public let trailingText: String?
    public let isChecked: Bool
    public let isDisabled: Bool
    public let hasLeadingGroupGap: Bool
    public let kind: Kind

    public var submenuChildren: [DesktopMenuNode]? { if case .submenu(let c) = kind { return c } else { return nil } }
    public var hasSubmenu: Bool { submenuChildren != nil }
}

public struct DesktopMenuLevelModel {
    public static let outerPadding: CGFloat = DS.Space.s2
    public static let rowHeight: CGFloat = DS.Space.menuRowHeight
    public static let rowHorizontalPadding: CGFloat = DS.Space.s3
    public static let rowLeadingPaddingWithCheck: CGFloat = DS.Space.s2
    public static let groupGap: CGFloat = DS.Space.s2
    public static let checkGutterWidth: CGFloat = DS.Space.s4
    public static let compactMinWidth: CGFloat = 112
    public static let standardMinWidth: CGFloat = 168
    public static let maxWidth: CGFloat = 320

    public static func rowLeadingPadding(hasCheckGutter: Bool) -> CGFloat {
        hasCheckGutter ? rowLeadingPaddingWithCheck : rowHorizontalPadding
    }

    public let groups: [[DesktopMenuRowModel]]
    public let flatRows: [DesktopMenuRowModel]
    public let needsCheckGutter: Bool
    public let isScrollable: Bool
    public let width: CGFloat
    public let panelHeight: CGFloat
    public let rowTopOffsets: [CGFloat]

    public init(nodes: [DesktopMenuNode]) {
        var builtGroups: [[DesktopMenuRowModel]] = []
        var flat: [DesktopMenuRowModel] = []
        var offsets: [CGFloat] = []
        var anyCheck = false
        var y = Self.outerPadding

        for groupNodes in Self.normalizeToGroups(nodes) {
            var rows: [DesktopMenuRowModel] = []
            for node in groupNodes {
                let startsNewGroup = rows.isEmpty && !builtGroups.isEmpty
                let row: DesktopMenuRowModel
                switch node {
                case .item(let id, let title, let tr, let sel, let dis, let act):
                    row = .init(
                        id: id, title: title, flatIndex: flat.count, trailingText: tr,
                        isChecked: sel, isDisabled: dis, hasLeadingGroupGap: startsNewGroup, kind: .action(act)
                    )
                case .toggle(let id, let title, let on, let tr, let dis, let act):
                    row = .init(
                        id: id, title: title, flatIndex: flat.count, trailingText: tr,
                        isChecked: on, isDisabled: dis, hasLeadingGroupGap: startsNewGroup, kind: .action(act)
                    )
                case .submenu(let id, let title, let tr, let sel, _, let ch):
                    row = .init(
                        id: id, title: title, flatIndex: flat.count, trailingText: tr,
                        isChecked: sel, isDisabled: false, hasLeadingGroupGap: startsNewGroup, kind: .submenu(ch)
                    )
                case .group: continue
                }
                if startsNewGroup { y += Self.groupGap }
                anyCheck = anyCheck || row.isChecked
                rows.append(row)
                flat.append(row)
                offsets.append(y)
                y += Self.rowHeight
            }
            if !rows.isEmpty { builtGroups.append(rows) }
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

    public func rowScreenRect(at flatIndex: Int, in panelFrame: CGRect, scrollOffsetY: CGFloat = 0) -> CGRect {
        guard flatIndex >= 0 && flatIndex < rowTopOffsets.count else { return .zero }
        let topY = panelFrame.maxY - (rowTopOffsets[flatIndex] - scrollOffsetY)
        return CGRect(
            x: panelFrame.minX + Self.outerPadding, y: topY - Self.rowHeight,
            width: panelFrame.width - Self.outerPadding * 2, height: Self.rowHeight
        )
    }

    public func rowIndex(atScreenPoint point: CGPoint, in panelFrame: CGRect, scrollOffsetY: CGFloat = 0) -> Int? {
        guard panelFrame.contains(point), !rowTopOffsets.isEmpty else { return nil }
        let y = (panelFrame.maxY - point.y) + scrollOffsetY
        var low = 0
        var high = rowTopOffsets.count
        while low < high {
            let mid = low + (high - low) / 2
            if rowTopOffsets[mid] <= y {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let candidate = low - 1
        guard candidate >= 0 else { return nil }
        let top = rowTopOffsets[candidate]
        return (y >= top && y < top + Self.rowHeight) ? candidate : nil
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

    public static func computeWidth(
        rows: [DesktopMenuRowModel],
        hasCheckGutter: Bool,
        onMeasureRow: (() -> Void)? = nil
    ) -> CGFloat {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody]
        let trailAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody(tabular: true)]
        let chevronW = Reicon.OpticalSize.chevron.frameSize
        let leadingPad = rowLeadingPadding(hasCheckGutter: hasCheckGutter)
        let base = outerPadding * 2 + leadingPad + rowHorizontalPadding + (hasCheckGutter ? checkGutterWidth + DS.Space.s1 : 0)
        var hasRightColumn = false
        var widest = compactMinWidth
        for row in rows {
            if !hasRightColumn && (row.hasSubmenu || (row.trailingText?.isEmpty == false)) {
                hasRightColumn = true
                if widest < standardMinWidth { widest = standardMinWidth }
            }
            onMeasureRow?()
            var w = base + ceil((row.title as NSString).size(withAttributes: titleAttrs).width)
            if w >= maxWidth { return maxWidth }
            if let trailing = row.trailingText, !trailing.isEmpty {
                w += DS.Space.s4 + ceil((trailing as NSString).size(withAttributes: trailAttrs).width)
                if row.hasSubmenu { w += DS.Space.s1 + chevronW }
            } else if row.hasSubmenu {
                w += DS.Space.s3 + chevronW
            }
            if w > widest { widest = w }
            if widest >= maxWidth { return maxWidth }
        }
        let floorWidth = hasRightColumn ? standardMinWidth : compactMinWidth
        return min(maxWidth, max(floorWidth, ceil(widest / 4.0) * 4.0))
    }
}
