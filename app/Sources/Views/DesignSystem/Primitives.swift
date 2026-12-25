import AppKit
import IELTSData
import SwiftUI

internal extension String {
    var dsTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var dsNonEmpty: String? {
        let t = dsTrimmed
        return t.isEmpty ? nil : t
    }
}

internal func dsWithMotion(reduceMotion: Bool, duration: Double = DS.Motion.select, _ body: () -> Void) {
    if reduceMotion { body() } else { withAnimation(.easeOut(duration: duration), body) }
}

internal final class DSPassiveNSView: NSView {
    var usesFlippedCoordinates = false
    override var isFlipped: Bool { usesFlippedCoordinates }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

internal extension View {
    @ViewBuilder
    func dsInSlot(_ slot: CGSize?) -> some View {
        if let slot { Color.clear.frame(width: slot.width, height: slot.height).overlay { self } } else { self }
    }

    @ViewBuilder
    func dsOptionalHelp(_ tooltip: String?) -> some View {
        if let tooltip, !tooltip.isEmpty { help(tooltip) } else { self }
    }

    func dsTrackHover(_ isHovered: Binding<Bool>) -> some View {
        onHover { if isHovered.wrappedValue != $0 { isHovered.wrappedValue = $0 } }
    }

    func dsInteractiveControl(isDisabled: Bool, isHovered: Binding<Bool>, label: String, tooltip: String?) -> some View {
        disabled(isDisabled).dsTrackHover(isHovered).accessibilityLabel(label).dsOptionalHelp(tooltip)
    }

    func dsHoverOpacity(isDisabled: Bool, isHovered: Bool, reduceMotion: Bool) -> some View {
        opacity(isDisabled ? DS.Color.disabledOpacity : 1.0)
            .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
    }

    func dsPressScale(isPressed: Bool, scales: Bool, reduceMotion: Bool) -> some View {
        scaleEffect(isPressed && scales && !reduceMotion ? 0.985 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: isPressed)
    }

    func dsFlushRailPill(
        fill: Color, leadingOutset: CGFloat = 0, trailingOutset: CGFloat = 0,
        verticalOutset: CGFloat = 0, cornerRadius: CGFloat = DS.Radius.r8
    ) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
                .padding(.leading, -leadingOutset).padding(.trailing, -trailingOutset).padding(.vertical, -verticalOutset)
        }
        .contentShape(DSOutsetRoundedRectShape(
            cornerRadius: cornerRadius, leadingOutset: leadingOutset,
            trailingOutset: trailingOutset, verticalOutset: verticalOutset
        ))
    }
}

internal func dsInteractiveFill(
    isDisabled: Bool, isPressed: Bool, isActive: Bool, isHovered: Bool, showsHoverFill: Bool = true
) -> Color {
    guard !isDisabled else { return .clear }
    if isPressed { return DS.Color.fillPressed }
    if isActive { return DS.Color.fillSelected }
    return (isHovered && showsHoverFill) ? DS.Color.fillHover : .clear
}

internal func dsIconPill(
    _ icon: ReiconName, iconSize: Reicon.OpticalSize, hitSize: CGFloat, foreground: Color,
    fill: Color, isDisabled: Bool, isHovered: Bool, reduceMotion: Bool
) -> some View {
    let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
    return Reicon(icon, size: iconSize, color: foreground).frame(width: hitSize, height: hitSize)
        .background { shape.fill(fill) }.contentShape(shape)
        .dsHoverOpacity(isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion)
}

public struct DSPressableButton<Label: View>: View {
    private struct RelayStyle: ButtonStyle {
        let scalesOnPress: Bool
        let reduceMotion: Bool
        let content: (Bool) -> Label
        func makeBody(configuration: Configuration) -> some View {
            content(configuration.isPressed)
                .dsPressScale(isPressed: configuration.isPressed, scales: scalesOnPress, reduceMotion: reduceMotion)
        }
    }

    private let scalesOnPress: Bool
    private let obsFallbackLabel: String?
    private let obsMeta: [String: String]?
    private let action: () -> Void
    private let label: (Bool) -> Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @Environment(\.obsControlId) private var obsControlId
    @Environment(\.obsSkipAutoClick) private var obsSkipAutoClick

    public init(scalesOnPress: Bool = false, action: @escaping () -> Void, @ViewBuilder label: @escaping (Bool) -> Label) {
        self.scalesOnPress = scalesOnPress
        self.obsFallbackLabel = nil
        self.obsMeta = nil
        self.action = action
        self.label = label
    }

    internal init(
        scalesOnPress: Bool = false,
        obsFallbackLabel: String?,
        obsMeta: [String: String]? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping (Bool) -> Label
    ) {
        self.scalesOnPress = scalesOnPress
        self.obsFallbackLabel = obsFallbackLabel
        self.obsMeta = obsMeta
        self.action = action
        self.label = label
    }

    public var body: some View {
        Button(action: handleAction) { EmptyView() }
            .buttonStyle(RelayStyle(scalesOnPress: scalesOnPress, reduceMotion: reduceMotion, content: label))
    }

    private func handleAction() {
        if !obsSkipAutoClick {
            let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
            let resolvedControlId = obsControlId?.dsNonEmpty ?? obsFallbackLabel?.dsNonEmpty ?? "button"
            var mergedMeta = obsEntityContext
            if let obsMeta {
                for (k, v) in obsMeta { mergedMeta[k] = v }
            }
            if let fallback = obsFallbackLabel?.dsNonEmpty, fallback != resolvedControlId {
                mergedMeta["label"] = fallback
            }
            let (entityType, entityId) = ObsContextHelper.resolveEntity(from: mergedMeta)
            recorder?.recordClick(
                controlId: resolvedControlId,
                surface: obsScreen,
                eventType: .uiClick,
                entityType: entityType,
                entityId: entityId,
                meta: mergedMeta.isEmpty ? nil : mergedMeta
            )
        }
        action()
    }
}

public enum DSFlushRail: Hashable, Sendable {
    case none, leading, trailing, horizontal
    public var isLeadingFlush: Bool { self == .leading || self == .horizontal }
    public var isTrailingFlush: Bool { self == .trailing || self == .horizontal }
}

public struct DSOutsetRoundedRectShape: Shape, Equatable {
    public var cornerRadius: CGFloat = DS.Radius.r8
    public var leadingOutset: CGFloat = 0
    public var trailingOutset: CGFloat = 0
    public var verticalOutset: CGFloat = 0

    public func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: CGRect(
            x: rect.minX - leadingOutset, y: rect.minY - verticalOutset,
            width: rect.width + leadingOutset + trailingOutset, height: rect.height + verticalOutset * 2
        ))
    }
}

extension DSOutsetRoundedRectShape {
    init(cornerRadius: CGFloat = DS.Radius.r8, horizontalOutset: CGFloat = 0, verticalOutset: CGFloat = 0) {
        self.init(
            cornerRadius: cornerRadius, leadingOutset: horizontalOutset,
            trailingOutset: horizontalOutset, verticalOutset: verticalOutset
        )
    }
}

public struct FlatTabs<Item: Identifiable & Hashable>: View {
    var items: [Item]
    @Binding var selection: Item
    var spacing: CGFloat = DS.Space.s1
    var namespace: Namespace.ID? = nil
    var indicatorID: String = "flat-tabs-selection-pill"
    var isItemDimmed: (Item) -> Bool = { _ in false }
    var tooltip: (Item) -> String? = { _ in nil }
    var title: (Item) -> String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.obsControlId) private var parentControlId
    @Namespace private var localNamespace
    @State private var hoveredItem: Item?

    public var body: some View {
        let ns = namespace ?? localNamespace
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        HStack(spacing: spacing) {
            ForEach(items) { item in
                let isSelected = selection == item
                let isHovered = hoveredItem == item
                let labelText = title(item)
                let tip = tooltip(item)
                let tabControlId = (parentControlId?.dsNonEmpty).map { "\($0):\(labelText)" } ?? "tab:\(labelText)"

                DSPressableButton(
                    obsFallbackLabel: labelText,
                    obsMeta: ["tab_title": labelText, "was_selected": isSelected ? "1" : "0"],
                    action: { selection = item }
                ) { isPressed in
                    let restFg = isItemDimmed(item)
                        ? DS.Color.inkSecondary.opacity(DS.Color.disabledOpacity) : DS.Color.inkSecondary
                    Text(labelText).font(isSelected ? DS.Font.bodyStrong : DS.Font.body)
                        .foregroundStyle((isSelected || isHovered || isPressed) ? DS.Color.ink : restFg)
                        .lineLimit(1).padding(.horizontal, DS.Space.s3).frame(height: DS.Space.buttonHeight)
                        .background {
                            ZStack {
                                if isSelected {
                                    shape.fill(DS.Color.fillSelected)
                                        .matchedGeometryEffect(id: indicatorID, in: ns).transition(.identity)
                                } else {
                                    shape.fill(isPressed ? DS.Color.fillPressed : (isHovered ? DS.Color.fillHover : .clear))
                                        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                                }
                            }
                        }
                        .contentShape(shape)
                }
                .obsControlId(tabControlId)
                .onHover { hovering in
                    let next = hovering ? item : (hoveredItem == item ? nil : hoveredItem)
                    if hoveredItem != next { hoveredItem = next }
                }
                .accessibilityLabel((tip?.isEmpty == false ? tip : nil) ?? labelText)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .dsOptionalHelp(tip)
            }
        }
        .animation(DS.Motion.tabIndicatorAnimation(reduceMotion: reduceMotion), value: selection)
    }
}

public struct DSIconButton: View {
    public enum LayoutMode: Hashable, Sendable {
        case fixed, inlineSlot, flushSlot, compactSlot
        case slot(width: CGFloat, height: CGFloat, hitSize: CGFloat = DS.Space.iconHitSize)

        var metrics: (slot: CGSize?, hit: CGFloat, icon: Reicon.OpticalSize) {
            switch self {
            case .fixed: (nil, DS.Space.iconHitSize, .standard)
            case .inlineSlot: (CGSize(width: DS.Space.iconSlotSize, height: DS.Font.lh20), DS.Space.iconHitSize, .body)
            case .flushSlot: (CGSize(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20), DS.Space.iconHitSize, .body)
            case .compactSlot: (CGSize(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20), DS.Space.compactHitSize, .body)
            case .slot(let w, let h, let hit): (CGSize(width: w, height: h), hit, .body)
            }
        }
    }

    private let icon: ReiconName
    private let label: String
    private let tooltip: String?
    private let layout: LayoutMode
    private let iconSize: Reicon.OpticalSize
    private let isActive: Bool
    private let isAccented: Bool
    private let showsHoverFill: Bool
    private let isDisabled: Bool
    private let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        let m = layout.metrics
        let button = DSPressableButton(obsFallbackLabel: label, action: action) { isPressed in
            let engaged = !isDisabled && (isActive || isHovered || isPressed)
            let fg = isAccented ? DS.Color.accent : (engaged ? DS.Color.ink : DS.Color.inkSecondary)
            let fill = dsInteractiveFill(
                isDisabled: isDisabled, isPressed: isPressed, isActive: isActive,
                isHovered: isHovered, showsHoverFill: showsHoverFill
            )
            dsIconPill(
                icon, iconSize: iconSize, hitSize: m.hit, foreground: fg,
                fill: fill, isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion
            )
        }
        .dsInteractiveControl(isDisabled: isDisabled, isHovered: $isHovered, label: label, tooltip: tooltip)

        button.dsInSlot(m.slot)
    }
}

extension DSIconButton {
    init(
        _ icon: ReiconName, label: String, tooltip: String? = nil, layout: LayoutMode = .fixed,
        iconSize: Reicon.OpticalSize? = nil, isActive: Bool = false, isAccented: Bool = false,
        showsHoverFill: Bool = true, isDisabled: Bool = false, action: @escaping () -> Void
    ) {
        self.init(
            icon: icon, label: label, tooltip: tooltip, layout: layout, iconSize: iconSize ?? layout.metrics.icon,
            isActive: isActive, isAccented: isAccented, showsHoverFill: showsHoverFill, isDisabled: isDisabled, action: action
        )
    }
}

private struct DSFilledButton: View {
    let isPrimary: Bool
    let title: String
    let icon: ReiconName?
    let compact: Bool
    let isDisabled: Bool
    let tooltip: String?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let fg = isPrimary ? DS.Color.accentOnFill : DS.Color.ink
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        DSPressableButton(
            scalesOnPress: !isDisabled,
            obsFallbackLabel: title,
            obsMeta: ["button_kind": isPrimary ? "primary" : "secondary"],
            action: action
        ) { isPressed in
            let activeSec = !isDisabled && (isHovered || isPressed)
            let base = isPrimary ? DS.Color.accent : (activeSec ? DS.Color.fillPressed : DS.Color.fillSelected)
            let pOv: Color = isPressed ? DS.Color.accentOverlayPressed : (isHovered ? DS.Color.accentOverlayHover : .clear)
            let ov: Color = isDisabled ? .clear : (isPrimary ? pOv : (isPressed ? DS.Color.fillHover : .clear))

            HStack(spacing: DS.Space.s1) {
                if let icon { Reicon(icon, size: .inline, color: fg) }
                Text(title).font(DS.Font.bodyStrong).foregroundStyle(fg).lineLimit(1)
            }
            .padding(.leading, icon != nil ? DS.Space.s3 : DS.Space.s4).padding(.trailing, DS.Space.s4)
            .frame(height: compact ? DS.Space.buttonHeight : DS.Space.primaryButtonHeight)
            .background { shape.fill(base).overlay { shape.fill(ov) } }.contentShape(shape)
            .dsHoverOpacity(isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion)
        }
        .dsInteractiveControl(isDisabled: isDisabled, isHovered: $isHovered, label: title, tooltip: tooltip)
    }
}

public struct DSPrimaryButton: View {
    private let content: DSFilledButton
    public init(
        _ title: String, icon: ReiconName? = nil, compact: Bool = false,
        isDisabled: Bool = false, tooltip: String? = nil, action: @escaping () -> Void
    ) {
        content = DSFilledButton(
            isPrimary: true, title: title, icon: icon, compact: compact, isDisabled: isDisabled, tooltip: tooltip, action: action
        )
    }
    public var body: some View { content }
}

public struct DSSecondaryButton: View {
    private let content: DSFilledButton
    public init(
        _ title: String, icon: ReiconName? = nil, compact: Bool = false,
        isDisabled: Bool = false, tooltip: String? = nil, action: @escaping () -> Void
    ) {
        content = DSFilledButton(
            isPrimary: false, title: title, icon: icon, compact: compact, isDisabled: isDisabled, tooltip: tooltip, action: action
        )
    }
    public var body: some View { content }
}

public struct DSTextButton: View {
    private let title: String
    private let icon: ReiconName?
    private let muted: Bool
    private let tabular: Bool
    private let flushRail: DSFlushRail
    private let slotHeight: CGFloat?
    private let isActive: Bool
    private let isDisabled: Bool
    private let tooltip: String?
    private let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        let inset = icon != nil ? DS.Space.s2 : DS.Space.s3
        let resolvedHeight = slotHeight ?? DS.Space.buttonHeight
        let vOutset = slotHeight != nil ? max(0, (DS.Space.buttonHeight - resolvedHeight) * 0.5) : 0
        let font = muted ? (tabular ? DS.Font.bodyTabular : DS.Font.body) : (tabular ? DS.Font.bodyStrongTabular : DS.Font.bodyStrong)

        DSPressableButton(obsFallbackLabel: title, action: action) { isPressed in
            let fg = (muted && !isHovered && !isActive && !isPressed) ? DS.Color.inkSecondary : DS.Color.ink
            let fill = dsInteractiveFill(isDisabled: isDisabled, isPressed: isPressed, isActive: isActive, isHovered: isHovered)
            HStack(spacing: DS.Space.s1) {
                if let icon { Reicon(icon, size: .inline, color: fg) }
                Text(title).font(font).foregroundStyle(fg).lineLimit(1)
            }
            .padding(.leading, flushRail.isLeadingFlush ? 0 : inset).padding(.trailing, flushRail.isTrailingFlush ? 0 : inset)
            .frame(height: resolvedHeight)
            .dsFlushRailPill(
                fill: fill, leadingOutset: flushRail.isLeadingFlush ? inset : 0,
                trailingOutset: flushRail.isTrailingFlush ? inset : 0, verticalOutset: vOutset
            )
            .dsHoverOpacity(isDisabled: isDisabled, isHovered: isHovered, reduceMotion: reduceMotion)
        }
        .dsInteractiveControl(isDisabled: isDisabled, isHovered: $isHovered, label: title, tooltip: tooltip)
    }
}

extension DSTextButton {
    public init(
        _ title: String, icon: ReiconName? = nil, muted: Bool = false, tabular: Bool = false,
        flushRail: DSFlushRail = .none, slotHeight: CGFloat? = nil, isActive: Bool = false,
        isDisabled: Bool = false, tooltip: String? = nil, action: @escaping () -> Void
    ) {
        self.init(
            title: title, icon: icon, muted: muted, tabular: tabular, flushRail: flushRail,
            slotHeight: slotHeight, isActive: isActive, isDisabled: isDisabled, tooltip: tooltip, action: action
        )
    }
}

public struct DSStatusPill: View {
    public enum Kind: Hashable, Sendable { case info, success, error }

    private let message: String
    private let kind: Kind
    private let actionTitle: String?
    private let onAction: (() -> Void)?
    private let onDismiss: (() -> Void)?
    @State private var isHovered = false

    public init(
        message: String, kind: Kind = .info,
        actionTitle: String? = nil, onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.message = message
        self.kind = kind
        self.actionTitle = actionTitle
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let icon: ReiconName = kind == .info ? .infoCircle3 : (kind == .success ? .check : .warning)
        HStack(alignment: .top, spacing: DS.Space.s2) {
            Reicon(icon, size: .body, color: DS.Color.ink)
            Text(message).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 320, alignment: .leading)
            if let actionTitle, let onAction {
                DSTextButton(actionTitle, flushRail: .horizontal, slotHeight: DS.Font.lh20, action: onAction)
                    .obsControlId("status_pill_action")
                    .fixedSize()
            }
            if let onDismiss {
                DSIconButton(.xmark, label: "关闭提示", tooltip: "关闭", layout: .inlineSlot, iconSize: .inline, action: onDismiss)
                    .obsControlId("status_pill_dismiss")
                    .intentReveal(isVisible: isHovered || kind == .error)
            }
        }
        .padding(.vertical, DS.Space.s3).padding(.horizontal, DS.Space.s4)
        .floatingSurface(cornerRadius: DS.Radius.r12).dsTrackHover($isHovered)
    }
}

public struct DSEmptyState: View {
    public enum Layout: Hashable, Sendable { case full, compact }
    private let title: String
    private let detail: String?
    private let icon: ReiconName?
    private let actionTitle: String?
    private let secondaryActionTitle: String?
    private let layout: Layout
    private let secondaryAction: (() -> Void)?
    private let action: (() -> Void)?

    public init(
        _ title: String,
        detail: String? = nil,
        icon: ReiconName? = nil,
        actionTitle: String? = nil,
        layout: Layout = .full,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.actionTitle = actionTitle
        self.secondaryActionTitle = nil
        self.layout = layout
        self.secondaryAction = nil
        self.action = action
    }

    public init(
        _ title: String,
        detail: String? = nil,
        icon: ReiconName? = nil,
        actionTitle: String,
        secondaryActionTitle: String,
        layout: Layout = .full,
        action: @escaping () -> Void,
        secondaryAction: @escaping () -> Void
    ) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.actionTitle = actionTitle
        self.secondaryActionTitle = secondaryActionTitle
        self.layout = layout
        self.secondaryAction = secondaryAction
        self.action = action
    }

    public var body: some View {
        let hasDetail = detail?.dsNonEmpty != nil
        VStack(spacing: layout == .full ? DS.Space.s3 : DS.Space.s2) {
            if let icon {
                Reicon(icon, size: layout == .full ? .standard : .body, color: DS.Color.inkSecondary)
            }
            Text(title)
                .font(hasDetail ? DS.Font.bodyStrong : DS.Font.body)
                .foregroundStyle(hasDetail ? DS.Color.ink : DS.Color.inkSecondary)
                .multilineTextAlignment(.center)
            if let detail = detail?.dsNonEmpty {
                Text(detail)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: layout == .full ? 360 : 280)
            }
            if actionTitle != nil || secondaryActionTitle != nil {
                HStack(spacing: DS.Space.s3) {
                    if let actionTitle, let action { DSTextButton(actionTitle, action: action) }
                    if let secondaryActionTitle, let secondaryAction {
                        DSTextButton(secondaryActionTitle, muted: true, action: secondaryAction)
                    }
                }
                .padding(.top, DS.Space.s1)
            }
        }
        .padding(layout == .full ? DS.Space.s16 : DS.Space.s6)
        .frame(maxWidth: .infinity, maxHeight: layout == .full ? .infinity : nil, alignment: .center)
    }
}

public struct DSLoadingState: View {
    private let message: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    public init(_ message: String? = nil) { self.message = message }

    public var body: some View {
        VStack(spacing: DS.Space.s3) {
            ProgressView().controlSize(.regular)
            if let message = message?.dsNonEmpty {
                Text(message).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            }
        }
        .opacity(isVisible ? 1 : 0).padding(DS.Space.s6).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(message?.dsNonEmpty ?? "加载中")
        .task {
            try? await Task.sleep(for: .milliseconds(120), clock: .suspending)
            guard !Task.isCancelled else { return }
            dsWithMotion(reduceMotion: reduceMotion, duration: DS.Motion.reveal) { isVisible = true }
        }
    }
}

public enum DSAppKitMenuBuilder {
    private final class AssocKeySentinel: NSObject, @unchecked Sendable {
        static let shared = AssocKeySentinel()
    }

    private final class MenuActionProxy: NSObject, NSMenuItemValidation {
        weak var target: AnyObject?
        let originalAction: Selector
        let obsSurface: String
        let obsMenuId: String
        let obsItemId: String
        let obsTitle: String
        let obsMeta: [String: String]?

        init(
            target: AnyObject?,
            originalAction: Selector,
            obsSurface: String,
            obsMenuId: String,
            obsItemId: String,
            obsTitle: String,
            obsMeta: [String: String]?
        ) {
            self.target = target
            self.originalAction = originalAction
            self.obsSurface = obsSurface
            self.obsMenuId = obsMenuId
            self.obsItemId = obsItemId
            self.obsTitle = obsTitle
            self.obsMeta = obsMeta
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            MainActor.assumeIsolated {
                let probe = NSMenuItem(title: menuItem.title, action: originalAction, keyEquivalent: menuItem.keyEquivalent)
                probe.tag = menuItem.tag
                probe.representedObject = menuItem.representedObject
                if let target {
                    if let validator = target as? NSMenuItemValidation {
                        return validator.validateMenuItem(probe)
                    }
                    return true
                }
                guard let resolved = NSApp.target(forAction: originalAction, to: nil, from: probe) else {
                    return false
                }
                if let validator = resolved as? NSMenuItemValidation {
                    return validator.validateMenuItem(probe)
                }
                return true
            }
        }

        @objc func invoke(_ sender: NSMenuItem) {
            MainActor.assumeIsolated {
                if let recorder = ObservabilityLifecycleBridge.currentRecorder {
                    var meta = obsMeta ?? [:]
                    meta["action"] = "select"
                    meta["item_title"] = obsTitle
                    meta["trigger"] = "context_menu"
                    if !obsMenuId.isEmpty { meta["menu_id"] = obsMenuId }
                    if !obsItemId.isEmpty { meta["item_id"] = obsItemId }
                    if sender.tag != 0 { meta["tag"] = "\(sender.tag)" }
                    recorder.recordClick(
                        controlId: obsItemId.isEmpty ? "context_menu:\(obsTitle)" : obsItemId,
                        surface: obsSurface,
                        eventType: .menuAction,
                        entityType: "context_menu",
                        entityId: obsMenuId.isEmpty ? obsTitle : obsMenuId,
                        meta: meta
                    )
                }
                _ = NSApp.sendAction(originalAction, to: target, from: sender)
            }
        }
    }

    public static func recordMenuOpen(
        menuId: String,
        surface: String,
        itemCount: Int,
        meta: [String: String]? = nil
    ) {
        guard let recorder = ObservabilityLifecycleBridge.currentRecorder else { return }
        var merged = meta ?? [:]
        merged["action"] = "open"
        merged["menu_id"] = menuId
        merged["item_count"] = "\(itemCount)"
        merged["trigger"] = "context_menu"
        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: merged)
        recorder.recordClick(
            controlId: menuId,
            surface: surface,
            eventType: .menuAction,
            entityType: entityType ?? "context_menu",
            entityId: entityId ?? menuId,
            meta: merged
        )
    }

    public static func makeItem(
        title: String, action: Selector? = nil, keyEquivalent: String = "",
        target: AnyObject? = nil, representedObject: Any? = nil,
        obsSurface: String = "", obsMenuId: String = "", obsItemId: String = "",
        obsMeta: [String: String]? = nil, obsSkipAutoLog: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = target
        item.representedObject = representedObject
        if let action, !obsSkipAutoLog {
            let proxy = MenuActionProxy(
                target: target,
                originalAction: action,
                obsSurface: obsSurface,
                obsMenuId: obsMenuId,
                obsItemId: obsItemId,
                obsTitle: title,
                obsMeta: obsMeta
            )
            item.target = proxy
            item.action = #selector(MenuActionProxy.invoke(_:))
            objc_setAssociatedObject(
                item,
                Unmanaged.passUnretained(AssocKeySentinel.shared).toOpaque(),
                proxy,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
        if !title.isEmpty { item.attributedTitle = NSAttributedString(string: title, attributes: [.font: DS.Font.nsBody]) }
        return item
    }

    public static func makeSubmenuItem(title: String, items: [NSMenuItem]) -> NSMenuItem {
        let submenu = NSMenu(title: title)
        items.forEach(submenu.addItem)
        let parent = makeItem(title: title)
        parent.submenu = submenu
        return parent
    }
}
