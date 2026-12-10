import AppKit
import SwiftUI

private struct DesktopMenuTrigger<Label: View>: View {
    var debugId: String? = nil
    var alignment: DesktopMenuAlignment = .leading
    var anchorOutsets: NSEdgeInsets = NSEdgeInsetsZero
    var hitOutsets: NSEdgeInsets? = nil
    var tooltip: String? = nil
    var isDisabled: Bool = false
    var onOpenChanged: ((Bool) -> Void)? = nil
    var nodes: () -> [DesktopMenuNode]
    @ViewBuilder var label: (_ isOpen: Bool, _ isPressed: Bool) -> Label

    @State private var triggerId = UUID()
    @State private var isOpen = false
    @State private var anchorBox = MenuAnchorBox()

    var body: some View {
        let hit = hitOutsets ?? anchorOutsets
        DSPressableButton(action: { openMenu(toggleIfOpen: true) }) { isPressed in
            label(isOpen, isPressed)
                .background(MenuTriggerAnchorRepresentable(box: anchorBox))
                .contentShape(DSOutsetRoundedRectShape(
                    cornerRadius: DS.Radius.r8, leadingOutset: hit.left,
                    trailingOutset: hit.right, verticalOutset: max(hit.top, hit.bottom)
                ))
        }
        .disabled(isDisabled)
        .onKeyPress(.downArrow) {
            guard !isDisabled else { return .ignored }
            openMenu(toggleIfOpen: false)
            return .handled
        }
        .onChange(of: isDisabled) { _, disabled in if disabled && isOpen { closeIfMine() } }
        .onAppear {
            if let debugId, !debugId.isEmpty {
                DesktopMenuDebugBridge.shared.register(debugId: debugId) { openMenu(toggleIfOpen: false) }
            }
        }
        .onDisappear {
            if let debugId, !debugId.isEmpty { DesktopMenuDebugBridge.shared.unregister(debugId: debugId) }
            closeIfMine()
            anchorBox.view = nil
        }
        .dsOptionalHelp(tooltip)
    }

    private func setOpen(_ next: Bool) {
        guard isOpen != next else { return }
        isOpen = next
        onOpenChanged?(next)
    }

    private func closeIfMine() {
        if DesktopMenuManager.shared.isMenuOpen(triggerId: triggerId) {
            DesktopMenuManager.shared.closeActiveMenu(animated: false)
        }
        setOpen(false)
    }

    private func openMenu(toggleIfOpen: Bool) {
        guard !isDisabled, let anchorView = anchorBox.view else { return }
        if toggleIfOpen, DesktopMenuManager.shared.isMenuOpen(triggerId: triggerId) { return closeIfMine() }
        setOpen(true)
        DesktopMenuManager.shared.openMenu(
            triggerId: triggerId, nodes: nodes(), triggerView: anchorView,
            alignment: alignment, anchorOutsets: anchorOutsets, onClosed: { setOpen(false) }
        )
    }
}

public struct DesktopMenuButton: View {
    public enum ChevronMode: Hashable, Sendable { case persistent, none }
    public enum Style: Hashable, Sendable { case standard, muted }

    var title: String
    var chevron: ChevronMode = .persistent
    var style: Style = .standard
    var flushRail: DSFlushRail = .none
    var compactSlot: Bool = false
    var maxWidth: CGFloat? = nil
    var debugId: String? = nil
    var alignment: DesktopMenuAlignment = .leading
    var tooltip: String? = nil
    var onOpenChanged: ((Bool) -> Void)? = nil
    var nodes: () -> [DesktopMenuNode]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        let leadInset: CGFloat = compactSlot ? DS.Space.s2 : DS.Space.s3
        let trailInset: CGFloat = chevron == .none ? leadInset : DS.Space.s2
        let leadOutset = flushRail.isLeadingFlush ? leadInset : 0
        let trailOutset = flushRail.isTrailingFlush ? trailInset : 0
        let vOutset: CGFloat = compactSlot ? DS.Space.s1 : 0
        let outsets = NSEdgeInsets(top: vOutset, left: leadOutset, bottom: vOutset, right: trailOutset)

        let trigger = DesktopMenuTrigger(
            debugId: debugId, alignment: alignment, anchorOutsets: outsets, tooltip: tooltip,
            onOpenChanged: onOpenChanged, nodes: nodes
        ) { isOpen, isPressed in
            let engaged = isOpen || isHovered || isPressed
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: isOpen, isHovered: isHovered)
            HStack(spacing: DS.Space.s1) {
                Text(title).font(style == .muted ? DS.Font.body : DS.Font.bodyStrong)
                    .foregroundStyle(style == .muted && !engaged ? DS.Color.inkSecondary : DS.Color.ink)
                    .lineLimit(1).truncationMode(.tail)
                if chevron == .persistent {
                    Reicon(.chevronDown, size: .chevron, color: engaged ? DS.Color.ink : DS.Color.inkSecondary)
                }
            }
            .padding(.leading, flushRail.isLeadingFlush ? 0 : leadInset)
            .padding(.trailing, flushRail.isTrailingFlush ? 0 : trailInset)
            .frame(height: compactSlot ? DS.Font.lh20 : DS.Space.buttonHeight)
            .dsFlushRailPill(fill: fill, leadingOutset: leadOutset, trailingOutset: trailOutset, verticalOutset: vOutset)
            .dsHoverOpacity(isDisabled: false, isHovered: isHovered, reduceMotion: reduceMotion)
            .dsTrackHover($isHovered)
        }

        if let maxWidth { trigger.frame(maxWidth: maxWidth, alignment: alignment == .trailing ? .trailing : .leading) }
        else { trigger }
    }
}

extension DesktopMenuButton {
    init(
        title: String, trailingChevron: Bool, style: Style = .standard, flushRail: DSFlushRail = .none,
        compactSlot: Bool = false, maxWidth: CGFloat? = nil, debugId: String? = nil,
        alignment: DesktopMenuAlignment = .leading, tooltip: String? = nil,
        onOpenChanged: ((Bool) -> Void)? = nil, nodes: @escaping () -> [DesktopMenuNode]
    ) {
        self.init(
            title: title, chevron: trailingChevron ? .persistent : .none, style: style, flushRail: flushRail,
            compactSlot: compactSlot, maxWidth: maxWidth, debugId: debugId, alignment: alignment,
            tooltip: tooltip, onOpenChanged: onOpenChanged, nodes: nodes
        )
    }
}

public struct DesktopMenuIconButton: View {
    private let icon: ReiconName
    private let label: String
    private let layout: DSIconButton.LayoutMode
    private let iconSize: Reicon.OpticalSize
    private let debugId: String?
    private let tooltip: String?
    private let alignment: DesktopMenuAlignment
    private let isDisabled: Bool
    private let onOpenChanged: ((Bool) -> Void)?
    private let buildNodes: () -> [DesktopMenuNode]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        let m = layout.metrics
        let outsets = m.slot.map {
            NSEdgeInsets(
                top: max(0, (m.hit - $0.height) * 0.5), left: max(0, (m.hit - $0.width) * 0.5),
                bottom: max(0, (m.hit - $0.height) * 0.5), right: max(0, (m.hit - $0.width) * 0.5)
            )
        } ?? NSEdgeInsetsZero

        DesktopMenuTrigger(
            debugId: debugId, alignment: alignment, anchorOutsets: outsets, tooltip: tooltip,
            isDisabled: isDisabled, onOpenChanged: onOpenChanged, nodes: buildNodes
        ) { isOpen, isPressed in
            let engaged = !isDisabled && (isOpen || isHovered || isPressed)
            let fill = dsInteractiveFill(isDisabled: isDisabled, isPressed: isPressed, isActive: isOpen, isHovered: isHovered)
            let pill = dsIconPill(
                icon, iconSize: iconSize, hitSize: m.hit, foreground: engaged ? DS.Color.ink : DS.Color.inkSecondary,
                fill: fill, isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion
            )
            .dsTrackHover($isHovered).accessibilityLabel(label)

            if let slot = m.slot { Color.clear.frame(width: slot.width, height: slot.height).overlay { pill } }
            else { pill }
        }
    }
}

extension DesktopMenuIconButton {
    init(
        _ icon: ReiconName = .more, label: String, layout: DSIconButton.LayoutMode = .fixed,
        iconSize: Reicon.OpticalSize? = nil, debugId: String? = nil, alignment: DesktopMenuAlignment = .trailing,
        tooltip: String? = nil, isDisabled: Bool = false, onOpenChanged: ((Bool) -> Void)? = nil,
        nodes: @escaping () -> [DesktopMenuNode]
    ) {
        self.init(
            icon: icon, label: label, layout: layout, iconSize: iconSize ?? layout.metrics.icon,
            debugId: debugId, tooltip: tooltip, alignment: alignment, isDisabled: isDisabled,
            onOpenChanged: onOpenChanged, buildNodes: nodes
        )
    }
}

public struct DesktopMenuChipTrigger: View {
    var title: String
    var tone: DSChip.Tone = .neutral
    var size: DSChip.Size = .regular
    var debugId: String? = nil
    var alignment: DesktopMenuAlignment = .leading
    var tooltip: String? = nil
    var nodes: () -> [DesktopMenuNode]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        let vOutset = max(0, (DS.Space.buttonHeight - size.height) * 0.5)
        DesktopMenuTrigger(
            debugId: debugId, alignment: alignment,
            hitOutsets: NSEdgeInsets(top: vOutset, left: 0, bottom: vOutset, right: 0),
            tooltip: tooltip, nodes: nodes
        ) { isOpen, isPressed in
            let bg: Color? = (isOpen || isPressed)
                ? (tone == .accent ? DS.Color.accentHighlight : DS.Color.fillPressed)
                : (isHovered ? (tone == .accent ? DS.Color.accentHighlight : DS.Color.fillSelected) : nil)
            DSChip(title, tone: tone, size: size, backgroundOverride: bg)
                .contentShape(DSOutsetRoundedRectShape(cornerRadius: DS.Radius.r8, verticalOutset: vOutset))
                .dsHoverOpacity(isDisabled: false, isHovered: isHovered, reduceMotion: reduceMotion)
                .dsTrackHover($isHovered).accessibilityLabel(title)
        }
    }
}

@MainActor private final class MenuAnchorBox { weak var view: NSView? }

private struct MenuTriggerAnchorRepresentable: NSViewRepresentable {
    final class AnchorNSView: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    let box: MenuAnchorBox
    func makeNSView(context: Context) -> AnchorNSView {
        let v = AnchorNSView()
        box.view = v
        return v
    }
    func updateNSView(_ nsView: AnchorNSView, context: Context) { box.view = nsView }
}
