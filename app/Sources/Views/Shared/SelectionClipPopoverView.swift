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
        let meaningH = draft.meaning.dsNonEmpty.map { DS.Space.s1 + lineHeight($0, maxLines: 4, asciiWeight: 0.52, contentWidth: w) } ?? 0
        return DS.Space.s4 * 2 + titleH + meaningH + DS.Space.s3 + DS.Space.buttonHeight
    }

    static func compute(for draft: SelectionClipDraft, in viewportSize: CGSize, popoverHeight: CGFloat) -> SelectionPopoverPlacement {
        let pad = DS.Space.s4
        let gap = DS.Space.s2
        let rawW = (viewportSize.width.isFinite && viewportSize.width > 0) ? viewportSize.width : 360
        let rawH = (viewportSize.height.isFinite && viewportSize.height > 0) ? viewportSize.height : 240
        let vw = max(rawW, 240)
        let vh = max(rawH, 200)
        let width = min(defaultWidth, max(208, vw - pad * 2))
        let height = (popoverHeight.isFinite && popoverHeight > 40 && popoverHeight < 2000) ? popoverHeight : fallbackHeight
        let anchors = [draft.anchorX, draft.anchorY, draft.anchorWidth, draft.anchorHeight]
        let hasAnchor = anchors.allSatisfy(\.isFinite) && anchors.contains { $0 > 0.5 }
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
    let onRemove: () -> Void
    let onDismiss: () -> Void

    @State private var isNoteExpanded = false
    @FocusState private var isNoteFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext

    private var trimmedMeaning: String { draft.meaning.dsTrimmed }
    private var hasPendingNote: Bool { note.dsNonEmpty != nil }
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
                        .obsControlId("selection_popover_lookup")
                    if let onToggleHighlight {
                        let hl = draft.overlapsHighlight
                        DSIconButton(
                            hl ? .eraser2 : .textHighlight, label: hl ? "取消高亮" : "高亮",
                            tooltip: hl ? "取消高亮 ⌘E" : "高亮 ⌘E", layout: .compactSlot, iconSize: .body,
                            isActive: hl, action: { triggerHighlight(onToggleHighlight) }
                        )
                        .obsControlId("selection_popover_highlight")
                    }
                    DSIconButton(
                        .edit2, label: isNoteExpanded ? "收起备注" : "添加备注", tooltip: isNoteExpanded ? "收起备注" : "添加备注",
                        layout: .compactSlot, iconSize: .body, isActive: isNoteExpanded, action: toggleNoteEditor
                    )
                    .obsControlId("selection_popover_toggle_note")
                }
                Spacer(minLength: DS.Space.s2)
                Group {
                    if isAlreadyClipped && !hasPendingNote {
                        DSSecondaryButton("已收入", icon: .frame5Filled, compact: true, tooltip: "取消收录", action: onRemove)
                            .obsControlId("selection_popover_unclip")
                    } else {
                        DSPrimaryButton(
                            isAlreadyClipped ? "更新备注" : "收入词句", compact: true,
                            tooltip: isAlreadyClipped ? "更新备注 ⌘S" : "收入词句 ⌘S", action: onSave
                        )
                        .obsControlId("selection_popover_save")
                        .keyboardShortcut("s", modifiers: .command)
                    }
                }
            }

            if isNoteExpanded {
                DSInputField(
                    text: $note, placeholder: "备注", size: .regular,
                    onSubmit: onSave, externalFocus: $isNoteFocused
                )
                .onExitCommand(perform: handleEscapeDismiss)
                .transition(.opacity)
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
        .onExitCommand(perform: handleEscapeDismiss)
        .background {
            ZStack {
                Button("", action: handleEscapeDismiss).keyboardShortcut(.cancelAction)
                if let onToggleHighlight, isNoteFocused {
                    Button("", action: { handleHighlightShortcut(onToggleHighlight) }).keyboardShortcut("e", modifiers: .command)
                }
            }
            .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    private var resolvedSurface: String {
        obsScreen.isEmpty ? "selection_clip_popover" : obsScreen
    }

    private func handleHighlightShortcut(_ handler: () -> Void) {
        var meta = obsEntityContext
        meta["skill"] = draft.skill.rawValue
        meta["was_highlighted"] = draft.overlapsHighlight ? "1" : "0"
        WindowKeyDownMonitor.recordHandledShortcut(
            actionId: "selection_popover_highlight",
            surface: resolvedSurface,
            keyCombo: "cmd+e",
            meta: meta
        )
        triggerHighlight(handler)
    }

    private func handleEscapeDismiss() {
        var meta = obsEntityContext
        meta["skill"] = draft.skill.rawValue
        meta["has_note_draft"] = hasPendingNote ? "1" : "0"
        WindowKeyDownMonitor.recordHandledShortcut(
            actionId: "selection_popover_dismiss",
            surface: resolvedSurface,
            keyCombo: "esc",
            meta: meta
        )
        if let pendingNote = note.dsNonEmpty {
            let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
            recorder?.recordInputEvent(
                surface: resolvedSurface,
                fieldName: "clip_note",
                action: "cancel",
                contentText: pendingNote,
                previousText: draft.note.dsNonEmpty,
                entityType: "study_clip",
                entityId: draft.skill.rawValue,
                trigger: "escape",
                outcome: "cancelled",
                meta: ["skill": draft.skill.rawValue, "selected_text": draft.selectedText]
            )
        }
        onDismiss()
    }

    private func triggerHighlight(_ handler: () -> Void) {
        isNoteFocused = false
        handler()
    }

    private func toggleNoteEditor() {
        let next = !isNoteExpanded
        let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        var meta = obsEntityContext
        meta["skill"] = draft.skill.rawValue
        meta["expanded"] = next ? "1" : "0"
        recorder?.recordUIEvent(
            type: .clipAction,
            entityType: "selection_clip",
            entityId: "toggle_note",
            meta: meta,
            surface: resolvedSurface,
            controlId: "selection_popover_toggle_note"
        )
        if next { onPinInteraction?() }
        dsWithMotion(reduceMotion: reduceMotion, duration: DS.Motion.select) { isNoteExpanded = next }
        if next { DispatchQueue.main.async { isNoteFocused = true } } else { isNoteFocused = false }
    }
}
