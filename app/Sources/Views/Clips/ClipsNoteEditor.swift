import AppKit
import SwiftUI

struct ClipsMultilineNoteEditor: View {
    @Binding var text: String
    var placeholder: String = "备注"
    var lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline
    var minHeight: CGFloat = 48
    var maxHeight: CGFloat = 200
    @Binding var isFocused: Bool
    var isInteractionEnabled: Bool = true
    let onCommitShortcut: () -> Void
    let onCancelShortcut: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        let fillColor = (isHovered && !isFocused) ? DS.Color.fillSelected : DS.Color.fillHover
        let borderColor: Color = isFocused ? DS.Color.hairline : .clear

        Text((text.isEmpty ? " " : text) + "\n")
            .font(DS.Font.body)
            .lineSpacing(lineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: minHeight, maxHeight: maxHeight, alignment: .topLeading)
            .clipped()
            .opacity(0)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineSpacing(lineSpacing)
                            .allowsHitTesting(false)
                    }
                    ClipsNoteNSTextViewRepresentable(
                        text: $text, isFocused: $isFocused, isInteractionEnabled: isInteractionEnabled, lineSpacing: lineSpacing,
                        onCommitShortcut: onCommitShortcut, onCancelShortcut: onCancelShortcut
                    )
                }
            }
            .padding(.horizontal, DS.Space.s3)
            .padding(.vertical, DS.Space.s2)
            .background(shape.fill(fillColor))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .dsTrackHover($isHovered)
            .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
            .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isFocused)
            .accessibilityLabel(placeholder)
    }
}

private struct ClipsNoteNSTextViewRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let isInteractionEnabled: Bool
    let lineSpacing: CGFloat
    let onCommitShortcut: () -> Void
    let onCancelShortcut: () -> Void

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ClipsNoteNSTextViewRepresentable
        weak var scrollView: NSScrollView?
        weak var textView: NoteEditorNSTextView?
        var lastSyncedFocusBinding = false
        var focusRequestGeneration: UInt64 = 0
        var isApplyingProgrammaticText = false
        var isDismantled = false
        var lastLaidOutText: String?
        var lastLaidOutSize = CGSize(width: -1, height: -1)
        var isScrollerUpdateScheduled = false

        init(parent: ClipsNoteNSTextViewRepresentable) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !isDismantled, !isApplyingProgrammaticText, let textView else { return }
            if parent.text != textView.string { parent.text = textView.string }
            updateScrollerVisibility(force: true)
        }

        func handleFocusChanged(_ focused: Bool) {
            guard !isDismantled else { return }
            let gen = focusRequestGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled, self.focusRequestGeneration == gen, let tv = self.textView else { return }
                let actual = (tv.window?.firstResponder === tv)
                guard actual == focused else { return }
                self.lastSyncedFocusBinding = actual
                if self.parent.isFocused != actual { self.parent.isFocused = actual }
            }
        }

        func scheduleFocusSync(desiredFocus: Bool) {
            guard !isDismantled else { return }
            focusRequestGeneration &+= 1
            let gen = focusRequestGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled, self.focusRequestGeneration == gen,
                      let tv = self.textView, let window = tv.window
                else { return }
                if desiredFocus {
                    if self.parent.isFocused, self.parent.isInteractionEnabled, window.firstResponder !== tv {
                        window.makeFirstResponder(tv)
                    }
                } else if window.firstResponder === tv {
                    window.makeFirstResponder(nil)
                }
            }
        }

        private func metricsChanged(text: String, size: CGSize) -> Bool {
            lastLaidOutText != text || abs(size.width - lastLaidOutSize.width) > 0.5 || abs(size.height - lastLaidOutSize.height) > 0.5
        }

        func scheduleScrollerVisibilityUpdateIfNeeded(currentText: String, contentSize: CGSize) {
            guard !isDismantled, !isScrollerUpdateScheduled, metricsChanged(text: currentText, size: contentSize) else { return }
            isScrollerUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isScrollerUpdateScheduled = false
                self.updateScrollerVisibility(force: false)
            }
        }

        func updateScrollerVisibility(force: Bool) {
            guard !isDismantled, let scrollView, let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            let text = tv.string
            let size = scrollView.contentView.bounds.size
            guard force || metricsChanged(text: text, size: size) else { return }
            lastLaidOutText = text
            lastLaidOutSize = size
            lm.ensureLayout(for: tc)
            let shouldShow = size.height > 0 && (lm.usedRect(for: tc).height + tv.textContainerInset.height * 2) > size.height + 4
            if scrollView.hasVerticalScroller != shouldShow { scrollView.hasVerticalScroller = shouldShow }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)

        let textView = NoteEditorNSTextView(frame: .zero, textContainer: container)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.insertionPointColor = DS.Color.nsInk
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = .zero
        textView.delegate = context.coordinator

        let coordinator = context.coordinator
        textView.onFocusChanged = { [weak coordinator] in coordinator?.handleFocusChanged($0) }
        textView.onCommitShortcut = { [weak coordinator] in coordinator?.parent.onCommitShortcut() }
        textView.onCancelShortcut = { [weak coordinator] in coordinator?.parent.onCancelShortcut() }
        textView.allowsFocus = isInteractionEnabled
        applyTypography(to: textView, string: text)

        scrollView.documentView = textView
        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.lastSyncedFocusBinding = isFocused && isInteractionEnabled
        if isFocused && isInteractionEnabled { coordinator.scheduleFocusSync(desiredFocus: true) }
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard !coordinator.isDismantled, let textView = coordinator.textView else { return }
        if nsView.scrollerStyle != .overlay { nsView.scrollerStyle = .overlay }

        if !textView.hasMarkedText() && textView.string != text {
            coordinator.isApplyingProgrammaticText = true
            let ranges = textView.selectedRanges
            applyTypography(to: textView, string: text)
            let maxLen = (text as NSString).length
            let restored = ranges.map { val -> NSValue in
                let r = val.rangeValue
                let loc = min(r.location, maxLen)
                return NSValue(range: NSRange(location: loc, length: min(r.length, maxLen - loc)))
            }
            if !restored.isEmpty { textView.selectedRanges = restored }
            coordinator.isApplyingProgrammaticText = false
        }

        textView.allowsFocus = isInteractionEnabled
        if !isInteractionEnabled {
            coordinator.lastSyncedFocusBinding = false
            coordinator.focusRequestGeneration &+= 1
            if textView.window?.firstResponder === textView { coordinator.scheduleFocusSync(desiredFocus: false) }
        } else if coordinator.lastSyncedFocusBinding != isFocused {
            coordinator.lastSyncedFocusBinding = isFocused
            coordinator.scheduleFocusSync(desiredFocus: isFocused)
        }
        coordinator.scheduleScrollerVisibilityUpdateIfNeeded(currentText: textView.string, contentSize: nsView.contentView.bounds.size)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.isDismantled = true
        coordinator.focusRequestGeneration &+= 1
        if let tv = coordinator.textView {
            tv.delegate = nil
            tv.onFocusChanged = nil
            tv.onCommitShortcut = nil
            tv.onCancelShortcut = nil
            if tv.window?.firstResponder === tv { tv.window?.makeFirstResponder(nil) }
        }
        coordinator.textView = nil
        coordinator.scrollView = nil
    }

    private func applyTypography(to textView: NSTextView, string: String) {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: lineSpacing)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInk, .paragraphStyle: paragraph,
        ]
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = attrs
        textView.textColor = DS.Color.nsInk
        textView.textStorage?.setAttributedString(NSAttributedString(string: string, attributes: attrs))
    }
}

private final class NoteEditorNSTextView: NSTextView {
    var allowsFocus = true
    var onFocusChanged: ((Bool) -> Void)?
    var onCommitShortcut: (() -> Void)?
    var onCancelShortcut: (() -> Void)?

    override var acceptsFirstResponder: Bool { allowsFocus && super.acceptsFirstResponder }

    override func becomeFirstResponder() -> Bool {
        guard allowsFocus, super.becomeFirstResponder() else { return false }
        onFocusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        onFocusChanged?(false)
        return true
    }

    private func isCommitKey(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76)
            && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard allowsFocus, window?.firstResponder === self, !hasMarkedText(), isCommitKey(event) else {
            return super.performKeyEquivalent(with: event)
        }
        onCommitShortcut?()
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard allowsFocus else { return }
        if !hasMarkedText() {
            if WorkbenchPreferencesStore.shared.matchesCancel(event, isTextInputFocused: true) {
                onCancelShortcut?()
                return
            }
            if isCommitKey(event) {
                onCommitShortcut?()
                return
            }
        }
        super.keyDown(with: event)
    }
}
