import IELTSData
import SwiftUI

enum PopoverArrowEdge: Equatable { case top, bottom }

struct SelectionPopoverPlacement: Equatable {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let arrowEdge: PopoverArrowEdge

    static let defaultWidth: CGFloat = 320
    static let fallbackHeight: CGFloat = 104

    private static func lineHeight(_ text: String, maxLines: CGFloat, asciiWeight: CGFloat, contentWidth: CGFloat) -> CGFloat {
        let units = text.unicodeScalars.reduce(CGFloat(0)) { $0 + ($1.value > 0x7F ? 1.0 : asciiWeight) }
        let lines = min(maxLines, max(1, ceil(units / (contentWidth / 14.0))))
        return lines * DS.Font.lh20 + max(0, lines - 1) * DS.Font.lineSpacingBodyMultiline
    }

    static func estimatedHeight(for draft: SelectionClipDraft) -> CGFloat {
        let w = defaultWidth - DS.Space.s4 * 2
        let titleH = lineHeight(draft.selectedText, maxLines: 3, asciiWeight: 0.54, contentWidth: w)
        let trimmed = draft.meaning.trimmingCharacters(in: .whitespacesAndNewlines)
        let meaningH = trimmed.isEmpty ? 0 : DS.Space.s1 + lineHeight(trimmed, maxLines: 4, asciiWeight: 0.52, contentWidth: w)
        return DS.Space.s4 * 2 + titleH + meaningH + DS.Space.s3 + DS.Space.buttonHeight
    }

    static func compute(for draft: SelectionClipDraft, in viewportSize: CGSize, popoverHeight: CGFloat) -> SelectionPopoverPlacement {
        let pad = DS.Space.s4
        let gap = DS.Space.s2
        let vw = max(viewportSize.width.isFinite ? viewportSize.width : 0, 360)
        let vh = max(viewportSize.height.isFinite ? viewportSize.height : 0, 240)
        let width = min(defaultWidth, max(240, vw - pad * 2))
        let height = (popoverHeight.isFinite && popoverHeight > 40 && popoverHeight < 2000) ? popoverHeight : fallbackHeight
        let hasAnchor = [draft.anchorX, draft.anchorY, draft.anchorWidth, draft.anchorHeight].allSatisfy(\.isFinite)
            && [draft.anchorX, draft.anchorY, draft.anchorWidth, draft.anchorHeight].contains { $0 > 0.5 }
        let selLeft = hasAnchor ? CGFloat(draft.anchorX) : (vw - 148) / 2
        let selTop = hasAnchor ? CGFloat(draft.anchorY) : vh * 0.36
        let selBottom = selTop + (hasAnchor ? max(CGFloat(draft.anchorHeight), 18) : 20)
        let centerX = min(max(selLeft + (hasAnchor ? max(CGFloat(draft.anchorWidth), 12) : 148) / 2, pad), vw - pad)
        let placeBelow = (vh - (selBottom + gap) - pad) >= min(height, (selTop - gap) - pad)
        func clamp(_ raw: CGFloat, _ upper: CGFloat) -> CGFloat { raw.isFinite ? min(max(raw, pad), max(pad, upper)) : pad }
        return SelectionPopoverPlacement(
            x: clamp(centerX - width / 2, vw - pad - width),
            y: clamp(placeBelow ? (selBottom + gap) : (selTop - gap - height), vh - pad - height),
            width: width, arrowEdge: placeBelow ? .top : .bottom
        )
    }
}

struct SelectionClipPopoverView: View {
    let draft: SelectionClipDraft
    @Binding var note: String
    var popoverWidth: CGFloat = SelectionPopoverPlacement.defaultWidth
    var isAlreadyClipped = false
    var isHoverPreview = false
    var onPinInteraction: (() -> Void)?
    let onLookUp: () -> Void
    var onToggleHighlight: (() -> Void)?
    let onSave: () -> Void
    let onDismiss: () -> Void

    @State private var isNoteExpanded = false
    @FocusState private var isNoteFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trimmedMeaning: String { draft.meaning.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasPendingNote: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var draftIdentity: String { "\(draft.selectedText)\u{0}\(draft.contextSentence)" }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            VStack(alignment: .leading, spacing: DS.Space.s1) {
                Text(draft.selectedText).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline).lineLimit(isHoverPreview ? 2 : 3)
                    .truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                if !trimmedMeaning.isEmpty {
                    Text(trimmedMeaning).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline).lineLimit(4)
                        .truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack(alignment: .center, spacing: DS.Space.s2) {
                HStack(spacing: DS.Space.iconSlotClusterSpacing) {
                    DSIconButton(.book2, label: "查词", tooltip: "查词", layout: .compactSlot, iconSize: .body, action: onLookUp)
                    if let onToggleHighlight {
                        let hl = draft.overlapsHighlight
                        DSIconButton(
                            hl ? .eraser2 : .textHighlight, label: hl ? "取消高亮" : "高亮",
                            tooltip: hl ? "取消高亮 ⌘E" : "高亮 ⌘E", layout: .compactSlot, iconSize: .body,
                            isActive: hl, action: { triggerHighlight(onToggleHighlight) }
                        )
                    }
                    DSIconButton(
                        .edit2, label: "备注", tooltip: "备注",
                        layout: .compactSlot, iconSize: .body, isActive: isNoteExpanded, action: toggleNoteEditor
                    )
                }
                Spacer(minLength: DS.Space.s2)
                if isAlreadyClipped && !hasPendingNote {
                    DSSecondaryButton("已收入", icon: .check, compact: true, tooltip: "已收入词句 · 可添加备注后更新", action: onSave)
                        .keyboardShortcut("s", modifiers: .command)
                } else {
                    DSPrimaryButton(
                        isAlreadyClipped ? "更新备注" : "收入词句", compact: true,
                        tooltip: isAlreadyClipped ? "更新备注 ⌘S" : "收入词句 ⌘S", action: onSave
                    )
                    .keyboardShortcut("s", modifiers: .command)
                }
            }

            if isNoteExpanded {
                DSInputField(text: $note, placeholder: "备注", size: .regular, onSubmit: onSave)
                    .focused($isNoteFocused).onExitCommand(perform: onDismiss).transition(.opacity)
            }
        }
        .padding(DS.Space.s4).frame(width: popoverWidth, alignment: .leading)
        .floatingSurface(cornerRadius: DS.Radius.r12)
        .onAppear { if hasPendingNote { isNoteExpanded = true } }
        .onChange(of: draftIdentity) { _, _ in
            guard !hasPendingNote else { return }
            isNoteExpanded = false
            isNoteFocused = false
        }
        .onExitCommand(perform: onDismiss)
        .background {
            ZStack {
                Button("", action: onDismiss).keyboardShortcut(.cancelAction)
                if let onToggleHighlight, isNoteFocused {
                    Button("", action: { triggerHighlight(onToggleHighlight) }).keyboardShortcut("e", modifiers: .command)
                }
            }
            .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    private func triggerHighlight(_ handler: () -> Void) {
        isNoteFocused = false
        handler()
    }

    private func toggleNoteEditor() {
        let next = !isNoteExpanded
        if next { onPinInteraction?() }
        if reduceMotion { isNoteExpanded = next } else { withAnimation(.easeOut(duration: DS.Motion.select)) { isNoteExpanded = next } }
        if next { DispatchQueue.main.async { isNoteFocused = true } } else { isNoteFocused = false }
    }
}
