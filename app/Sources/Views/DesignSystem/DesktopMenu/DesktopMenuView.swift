import AppKit
import SwiftUI

@MainActor
internal final class DesktopMenuLevelViewState: ObservableObject {
    @Published var highlightedRowId: String?
    @Published var expandedSubmenuRowId: String?
    @Published var scrollOffsetY: CGFloat = 0
    @Published var isVisible = false
    let model: DesktopMenuLevelModel

    init(model: DesktopMenuLevelModel) { self.model = model }

    func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<DesktopMenuLevelViewState, T>, to next: T) {
        if self[keyPath: keyPath] != next { self[keyPath: keyPath] = next }
    }
}

internal struct DesktopMenuLevelView: View {
    @ObservedObject var state: DesktopMenuLevelViewState
    let shadowPadding: CGFloat
    let reduceMotion: Bool
    let onRowClick: (DesktopMenuRowModel) -> Void

    var body: some View {
        listContent
            .frame(width: state.model.width, height: state.model.panelHeight, alignment: .topLeading)
            .floatingSurface(cornerRadius: DS.Radius.r12)
            .opacity(state.isVisible ? 1 : 0)
            .offset(y: state.isVisible || reduceMotion ? 0 : -4)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: state.isVisible)
            .padding(shadowPadding)
            .frame(width: state.model.width + shadowPadding * 2, height: state.model.panelHeight + shadowPadding * 2)
            .background(Color.clear)
    }

    @ViewBuilder
    private var listContent: some View {
        if state.model.isScrollable {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(state.model.flatRows) { row in
                        rowView(for: row)
                            .padding(.top, row.hasLeadingGroupGap ? DesktopMenuLevelModel.groupGap : 0)
                    }
                }
                .padding(DesktopMenuLevelModel.outerPadding)
            }
        } else {
            VStack(alignment: .leading, spacing: DesktopMenuLevelModel.groupGap) {
                ForEach(Array(state.model.groups.enumerated()), id: \.offset) { _, rows in
                    VStack(alignment: .leading, spacing: 0) { ForEach(rows, content: rowView(for:)) }
                }
            }
            .padding(DesktopMenuLevelModel.outerPadding)
        }
    }

    private func rowView(for row: DesktopMenuRowModel) -> some View {
        let isHighlighted = state.highlightedRowId == row.id || state.expandedSubmenuRowId == row.id
        return DesktopMenuRowView(
            id: row.id,
            title: row.title,
            trailingText: row.trailingText,
            isChecked: row.isChecked,
            isDisabled: row.isDisabled,
            hasSubmenu: row.hasSubmenu,
            needsCheckGutter: state.model.needsCheckGutter,
            isHighlighted: isHighlighted,
            onActivate: { onRowClick(row) }
        )
        .equatable()
    }
}

public struct DesktopMenuRowView: View, Equatable {
    public let id: String
    public let title: String
    public let trailingText: String?
    public let isChecked: Bool
    public let isDisabled: Bool
    public let hasSubmenu: Bool
    public let needsCheckGutter: Bool
    public let isHighlighted: Bool
    private let onActivate: () -> Void

    public init(
        id: String,
        title: String,
        trailingText: String? = nil,
        isChecked: Bool = false,
        isDisabled: Bool = false,
        hasSubmenu: Bool = false,
        needsCheckGutter: Bool = false,
        isHighlighted: Bool = false,
        onActivate: @escaping () -> Void = {}
    ) {
        self.id = id
        self.title = title
        self.trailingText = trailingText
        self.isChecked = isChecked
        self.isDisabled = isDisabled
        self.hasSubmenu = hasSubmenu
        self.needsCheckGutter = needsCheckGutter
        self.isHighlighted = isHighlighted
        self.onActivate = onActivate
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.trailingText == rhs.trailingText
            && lhs.isChecked == rhs.isChecked
            && lhs.isDisabled == rhs.isDisabled
            && lhs.hasSubmenu == rhs.hasSubmenu
            && lhs.needsCheckGutter == rhs.needsCheckGutter
            && lhs.isHighlighted == rhs.isHighlighted
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        Button { if !isDisabled { onActivate() } } label: {
            HStack(spacing: 0) {
                if needsCheckGutter {
                    Group { if isChecked { Reicon(.check, size: .inline, color: DS.Color.ink) } else { Color.clear } }
                        .frame(width: DesktopMenuLevelModel.checkGutterWidth, height: DS.Font.lh20).padding(.trailing, DS.Space.s1)
                }
                Text(title).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s3)
                if let trailing = trailingText, !trailing.isEmpty {
                    Text(trailing).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                        .padding(.trailing, hasSubmenu ? DS.Space.s1 : 0)
                }
                if hasSubmenu { Reicon(.chevronRight, size: .chevron, color: isHighlighted ? DS.Color.ink : DS.Color.inkSecondary) }
            }
            .padding(.leading, DesktopMenuLevelModel.rowLeadingPadding(hasCheckGutter: needsCheckGutter))
            .padding(.trailing, DesktopMenuLevelModel.rowHorizontalPadding)
            .frame(height: DesktopMenuLevelModel.rowHeight).frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(isHighlighted && !isDisabled ? DS.Color.fillSelected : .clear))
            .contentShape(shape).opacity(isDisabled ? DS.Color.disabledOpacity : 1)
        }
        .buttonStyle(.plain).disabled(isDisabled)
        .accessibilityLabel(title).accessibilityAddTraits(isChecked ? .isSelected : [])
    }
}
