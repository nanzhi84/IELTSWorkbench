import AppKit
import SwiftUI

@MainActor
final class ClipsNoteTextSizer {
    static let shared = ClipsNoteTextSizer()

    private struct MeasureKey: Hashable {
        let text: String
        let widthHalfPt: Int
        let lineSpacingTenths: Int
    }

    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
    private let heightCache = BoundedValueCache<MeasureKey, CGFloat>(countLimit: 128, label: "ClipsNoteTextSizer")

    private init() {
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
    }

    func measureHeight(text: String, width: CGFloat, lineSpacing: CGFloat) -> CGFloat {
        let safeWidth = (width.isFinite && width > 1) ? width : 400
        if text.isEmpty { return DS.Font.lh24 }
        let key = MeasureKey(
            text: text,
            widthHalfPt: Int((safeWidth * 2).rounded()),
            lineSpacingTenths: Int((lineSpacing * 10).rounded())
        )
        return heightCache.getOrInsert(key) {
            let paragraph = ReviewParagraphStyleCache.style(lineSpacing: lineSpacing)
            let sample = text.hasSuffix("\n") ? (text + " ") : text
            container.containerSize = NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude)
            storage.setAttributedString(NSAttributedString(
                string: sample,
                attributes: [.font: DS.Font.nsBody, .paragraphStyle: paragraph]
            ))
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            return ceil(max(DS.Font.lh24, used + DS.Space.s2))
        }
    }
}

enum ClipNoteActionTrigger: String, Sendable {
    case debounce = "debounce"
    case blur = "blur"
    case cmdReturn = "cmd_return"
    case clipSwitch = "switch"
    case cancel = "cancel"
    case button = "button"
    case retry = "retry"
    case flush = "flush"
}

struct ClipsMultilineNoteEditor: View {
    @Binding var text: String
    var placeholder: String = "备注"
    var lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline
    var minHeight: CGFloat = 48
    var maxHeight: CGFloat = 200
    @Binding var isFocused: Bool
    var isInteractionEnabled: Bool = true
    let onCommitShortcut: (ClipNoteActionTrigger) -> Void
    let onCancelShortcut: (ClipNoteActionTrigger) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.obsScreen) private var obsScreen
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        let fillColor = (isHovered && !isFocused) ? DS.Color.fillSelected : DS.Color.fillHover
        let borderColor: Color = isFocused ? DS.Color.hairline : .clear
        let resolvedSurface = obsScreen.isEmpty ? "clips.detail" : obsScreen

        ZStack(alignment: .topLeading) {
            if text.isEmpty && !isFocused {
                Text(placeholder)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary.opacity(DS.Color.disabledOpacity))
                    .lineSpacing(lineSpacing)
                    .allowsHitTesting(false)
            }
            ClipsNoteNSTextViewRepresentable(
                text: $text, isFocused: $isFocused, isInteractionEnabled: isInteractionEnabled,
                lineSpacing: lineSpacing, minHeight: minHeight, maxHeight: maxHeight,
                obsSurface: resolvedSurface,
                onCommitShortcut: onCommitShortcut, onCancelShortcut: onCancelShortcut
            )
        }
        .padding(.horizontal, DS.Space.s3)
        .padding(.vertical, DS.Space.s2)
        .background {
            shape
                .fill(fillColor)
                .contentShape(shape)
                .obsTap(controlId: "clip_note_editor_focus", surface: resolvedSurface) {
                    if isInteractionEnabled && !isFocused { isFocused = true }
                }
        }
        .overlay { shape.strokeBorder(borderColor, lineWidth: 1).allowsHitTesting(false) }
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
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let obsSurface: String
    let onCommitShortcut: (ClipNoteActionTrigger) -> Void
    let onCancelShortcut: (ClipNoteActionTrigger) -> Void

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
            guard !isDismantled, let scrollView, let tv = textView else { return }
            let text = tv.string
            let size = scrollView.contentView.bounds.size
            guard force || metricsChanged(text: text, size: size) else { return }
            lastLaidOutText = text
            lastLaidOutSize = size
            let measured = ClipsNoteTextSizer.shared.measureHeight(text: text, width: size.width, lineSpacing: parent.lineSpacing)
            let shouldShow = size.height > 0 && measured > size.height + 4
            if scrollView.hasVerticalScroller != shouldShow { scrollView.hasVerticalScroller = shouldShow }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        if let proposedW = proposal.width, proposedW == 0 { return CGSize(width: 0, height: minHeight) }
        let fallbackWidth = nsView.contentView.bounds.width > 1 ? nsView.contentView.bounds.width : 400
        let resolvedWidth = proposal.width.flatMap { ($0.isFinite && $0 > 1) ? $0 : nil } ?? fallbackWidth
        let measured = ClipsNoteTextSizer.shared.measureHeight(text: text, width: resolvedWidth, lineSpacing: lineSpacing)
        return CGSize(width: resolvedWidth, height: min(maxHeight, max(minHeight, measured)))
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = NoteEditorNSTextView(frame: .zero)
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.minSize = NSSize(width: 0, height: minHeight)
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
        textView.obsSurface = obsSurface
        textView.onFocusChanged = { [weak coordinator] in coordinator?.handleFocusChanged($0) }
        textView.onCommitShortcut = { [weak coordinator] trigger in coordinator?.parent.onCommitShortcut(trigger) }
        textView.onCancelShortcut = { [weak coordinator] trigger in coordinator?.parent.onCancelShortcut(trigger) }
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
        if textView.minSize.height != minHeight { textView.minSize = NSSize(width: 0, height: minHeight) }
        textView.obsSurface = obsSurface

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
            tv.removeOutsideClickMonitor()
            (tv.delegate, tv.onFocusChanged, tv.onCommitShortcut, tv.onCancelShortcut) = (nil, nil, nil, nil)
            if tv.window?.firstResponder === tv { tv.window?.makeFirstResponder(nil) }
        }
        (coordinator.textView, coordinator.scrollView) = (nil, nil)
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

public final class NoteEditorNSTextView: NSTextView {
    public static let containerHorizontalPadding: CGFloat = DS.Space.s3
    public static let containerVerticalPadding: CGFloat = DS.Space.s2

    public var allowsFocus = true
    var obsSurface = "clips.detail"
    public var onFocusChanged: ((Bool) -> Void)?
    var onCommitShortcut: ((ClipNoteActionTrigger) -> Void)?
    var onCancelShortcut: ((ClipNoteActionTrigger) -> Void)?
    private var outsideClickMonitor: Any?

    public var isOutsideClickMonitorInstalled: Bool { outsideClickMonitor != nil }

    deinit { WindowKeyDownMonitor.removeMonitorSafely(outsideClickMonitor) }

    public override var acceptsFirstResponder: Bool { allowsFocus && super.acceptsFirstResponder }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { removeOutsideClickMonitor() }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func becomeFirstResponder() -> Bool {
        guard allowsFocus, super.becomeFirstResponder() else { return false }
        installOutsideClickMonitorIfNeeded()
        onFocusChanged?(true)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        removeOutsideClickMonitor()
        onFocusChanged?(false)
        return true
    }

    func installOutsideClickMonitorIfNeeded() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated { _ = self?.handleOutsideClickEvent(event) }
            return event
        }
    }

    func removeOutsideClickMonitor() {
        guard let monitor = outsideClickMonitor else { return }
        outsideClickMonitor = nil
        NSEvent.removeMonitor(monitor)
    }

    public func containsWindowPoint(_ windowPoint: NSPoint) -> Bool {
        let containerView: NSView = enclosingScrollView ?? self
        guard !containerView.bounds.isEmpty else { return false }
        let localPoint = containerView.convert(windowPoint, from: nil)
        let expandedBounds = containerView.bounds.insetBy(
            dx: -Self.containerHorizontalPadding,
            dy: -Self.containerVerticalPadding
        )
        return expandedBounds.contains(localPoint)
    }

    @discardableResult
    public func handleOutsideClickEvent(_ event: NSEvent) -> NSEvent? {
        guard let window, window.firstResponder === self, event.window === window else { return event }
        if !containsWindowPoint(event.locationInWindow) {
            window.makeFirstResponder(nil)
        }
        return event
    }

    private func isCommitKey(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76)
            && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard allowsFocus, window?.firstResponder === self, !hasMarkedText(), isCommitKey(event) else {
            return super.performKeyEquivalent(with: event)
        }
        WindowKeyDownMonitor.recordHandledShortcut(actionId: "clip_note_commit", surface: obsSurface, event: event)
        onCommitShortcut?(.cmdReturn)
        return true
    }

    public override func keyDown(with event: NSEvent) {
        guard allowsFocus else { return }
        if !hasMarkedText() {
            if WorkbenchPreferencesStore.shared.matchesCancel(event, isTextInputFocused: true) {
                WindowKeyDownMonitor.recordHandledShortcut(actionId: "clip_note_cancel", surface: obsSurface, event: event)
                onCancelShortcut?(.cancel)
                return
            }
            if isCommitKey(event) {
                WindowKeyDownMonitor.recordHandledShortcut(actionId: "clip_note_commit", surface: obsSurface, event: event)
                onCommitShortcut?(.cmdReturn)
                return
            }
        }
        super.keyDown(with: event)
    }
}
