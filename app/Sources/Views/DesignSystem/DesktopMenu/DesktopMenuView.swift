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
        let listBody = VStack(alignment: .leading, spacing: DesktopMenuLevelModel.groupGap) {
            ForEach(Array(state.model.groups.enumerated()), id: \.offset) { _, rows in
                VStack(alignment: .leading, spacing: 0) { ForEach(rows, content: rowView(for:)) }
            }
        }
        .padding(DesktopMenuLevelModel.outerPadding)

        Group { if state.model.isScrollable { ScrollView(.vertical) { listBody } } else { listBody } }
            .frame(width: state.model.width, height: state.model.panelHeight, alignment: .topLeading)
            .floatingSurface(cornerRadius: DS.Radius.r12)
            .opacity(state.isVisible ? 1 : 0)
            .offset(y: state.isVisible || reduceMotion ? 0 : -4)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: state.isVisible)
            .padding(shadowPadding)
            .frame(width: state.model.width + shadowPadding * 2, height: state.model.panelHeight + shadowPadding * 2)
            .background(Color.clear)
    }

    private func rowView(for row: DesktopMenuRowModel) -> some View {
        let isHighlighted = state.highlightedRowId == row.id || state.expandedSubmenuRowId == row.id
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        return Button { if !row.isDisabled { onRowClick(row) } } label: {
            HStack(spacing: 0) {
                if state.model.needsCheckGutter {
                    Group { if row.isChecked { Reicon(.check, size: .inline, color: DS.Color.ink) } else { Color.clear } }
                        .frame(width: DesktopMenuLevelModel.checkGutterWidth, height: DS.Font.lh20).padding(.trailing, DS.Space.s1)
                }
                Text(row.title).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s3)
                if let trailing = row.trailingText, !trailing.isEmpty {
                    Text(trailing).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                        .padding(.trailing, row.hasSubmenu ? DS.Space.s1 : 0)
                }
                if row.hasSubmenu { Reicon(.chevronRight, size: .chevron, color: isHighlighted ? DS.Color.ink : DS.Color.inkSecondary) }
            }
            .padding(.leading, DesktopMenuLevelModel.rowLeadingPadding(hasCheckGutter: state.model.needsCheckGutter))
            .padding(.trailing, DesktopMenuLevelModel.rowHorizontalPadding)
            .frame(height: DesktopMenuLevelModel.rowHeight).frame(maxWidth: .infinity, alignment: .leading)
            .background { shape.fill(isHighlighted && !row.isDisabled ? DS.Color.fillSelected : .clear) }
            .contentShape(shape).opacity(row.isDisabled ? DS.Color.disabledOpacity : 1)
        }
        .buttonStyle(.plain).disabled(row.isDisabled)
        .accessibilityLabel(row.title).accessibilityAddTraits(row.isChecked ? .isSelected : [])
    }
}
