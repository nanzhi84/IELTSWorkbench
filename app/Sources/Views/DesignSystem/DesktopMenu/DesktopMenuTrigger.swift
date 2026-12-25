import AppKit
import SwiftUI

private struct DesktopMenuTrigger<Label: View>: View {
    var debugId: String? = nil
    var obsFallbackMenuId: String? = nil
    var alignment: DesktopMenuAlignment = .leading
    var anchorOutsets: NSEdgeInsets = NSEdgeInsetsZero
    var hitOutsets: NSEdgeInsets? = nil
    var tooltip: String? = nil
    var isDisabled: Bool = false
    var onOpenChanged: ((Bool) -> Void)? = nil
    var nodes: () -> [DesktopMenuNode]
    @ViewBuilder var label: (_ isOpen: Bool, _ isPressed: Bool) -> Label

    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @Environment(\.obsControlId) private var obsControlId
    @State private var triggerId = UUID()
    @State private var isOpen = false
    @State private var anchorBox = MenuAnchorBox()

    var body: some View {
        let hit = hitOutsets ?? anchorOutsets
        DSPressableButton(action: { openMenu(toggleIfOpen: true, openTrigger: "click") }) { isPressed in
            label(isOpen, isPressed)
                .background { MenuTriggerAnchorRepresentable(box: anchorBox) }
                .contentShape(DSOutsetRoundedRectShape(
                    cornerRadius: DS.Radius.r8, leadingOutset: hit.left,
                    trailingOutset: hit.right, verticalOutset: max(hit.top, hit.bottom)
                ))
        }
        .obsSkipAutoClick(true)
        .disabled(isDisabled)
        .onKeyPress(.downArrow) {
            guard !isDisabled else { return .ignored }
            openMenu(toggleIfOpen: false, openTrigger: "keyboard")
            return .handled
        }
        .onChange(of: isDisabled) { _, disabled in if disabled && isOpen { closeIfMine(reason: "disabled") } }
        .onAppear { DesktopMenuDebugBridge.shared.register(debugId: debugId) { openMenu(toggleIfOpen: false, openTrigger: "debug") } }
        .onDisappear {
            DesktopMenuDebugBridge.shared.unregister(debugId: debugId)
            closeIfMine(reason: "disappear")
            anchorBox.view = nil
        }
        .dsOptionalHelp(tooltip)
    }

    private func setOpen(_ next: Bool) {
        guard isOpen != next else { return }
        isOpen = next
        onOpenChanged?(next)
    }

    private func closeIfMine(reason: String) {
        if DesktopMenuManager.shared.isMenuOpen(triggerId: triggerId) {
            DesktopMenuManager.shared.closeActiveMenu(animated: false, reason: reason)
        }
        setOpen(false)
    }

    private func openMenu(toggleIfOpen: Bool, openTrigger: String) {
        guard !isDisabled, let anchorView = anchorBox.view else { return }
        if toggleIfOpen, DesktopMenuManager.shared.isMenuOpen(triggerId: triggerId) { return closeIfMine(reason: "toggle") }
        setOpen(true)
        let resolvedMenuId = obsControlId?.dsNonEmpty ?? debugId?.dsNonEmpty ?? obsFallbackMenuId?.dsNonEmpty ?? "menu"
        DesktopMenuManager.shared.openMenu(
            triggerId: triggerId, nodes: nodes(), triggerView: anchorView,
            alignment: alignment, anchorOutsets: anchorOutsets,
            obsMenuId: resolvedMenuId, obsSurface: obsScreen,
            obsEntityContext: obsEntityContext, obsOpenTrigger: openTrigger,
            onClosed: { setOpen(false) }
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
            debugId: debugId, obsFallbackMenuId: title, alignment: alignment, anchorOutsets: outsets, tooltip: tooltip,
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
        let outsets = m.slot.map { slot -> NSEdgeInsets in
            let dv = max(0, (m.hit - slot.height) * 0.5)
            let dh = max(0, (m.hit - slot.width) * 0.5)
            return NSEdgeInsets(top: dv, left: dh, bottom: dv, right: dh)
        } ?? NSEdgeInsetsZero

        DesktopMenuTrigger(
            debugId: debugId, obsFallbackMenuId: label, alignment: alignment, anchorOutsets: outsets, tooltip: tooltip,
            isDisabled: isDisabled, onOpenChanged: onOpenChanged, nodes: buildNodes
        ) { isOpen, isPressed in
            let engaged = !isDisabled && (isOpen || isHovered || isPressed)
            let fill = dsInteractiveFill(isDisabled: isDisabled, isPressed: isPressed, isActive: isOpen, isHovered: isHovered)
            dsIconPill(
                icon, iconSize: iconSize, hitSize: m.hit, foreground: engaged ? DS.Color.ink : DS.Color.inkSecondary,
                fill: fill, isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion
            )
            .dsTrackHover($isHovered).accessibilityLabel(label).dsInSlot(m.slot)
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
            debugId: debugId, obsFallbackMenuId: title, alignment: alignment,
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
    let box: MenuAnchorBox
    func makeNSView(context: Context) -> DSPassiveNSView {
        let v = DSPassiveNSView()
        box.view = v
        return v
    }
    func updateNSView(_ nsView: DSPassiveNSView, context: Context) { box.view = nsView }
}
