import AppKit
import IELTSData
import SwiftUI

public struct DSInputField: View {
    public enum Size: Hashable, Sendable { case regular, large }

    @Binding var text: String
    var placeholder: String
    var icon: ReiconName? = nil
    var size: Size = .regular
    var showsFocusRing: Bool = false
    var showsClearButton: Bool = false
    var clearTooltip: String = "清除"
    var onClear: (() -> Void)? = nil
    var onSubmit: (() -> Void)? = nil
    var obsInputId: String? = nil
    var obsSurface: String? = nil
    var obsEntityType: String = ""
    var obsEntityId: String = ""
    var obsDebounceMs: Int = 0
    var externalFocus: FocusState<Bool>.Binding? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var envScreen
    @Environment(\.obsEntityContext) private var entityContext
    @FocusState private var internalFocus: Bool
    @State private var isHovered = false
    @State private var lastCommittedValue: String
    @State private var debounceTask: Task<Void, Never>?

    public init(
        text: Binding<String>,
        placeholder: String,
        icon: ReiconName? = nil,
        size: Size = .regular,
        showsFocusRing: Bool = false,
        showsClearButton: Bool = false,
        clearTooltip: String = "清除",
        onClear: (() -> Void)? = nil,
        onSubmit: (() -> Void)? = nil,
        obsInputId: String? = nil,
        obsSurface: String? = nil,
        obsEntityType: String = "",
        obsEntityId: String = "",
        obsDebounceMs: Int = 0,
        externalFocus: FocusState<Bool>.Binding? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.icon = icon
        self.size = size
        self.showsFocusRing = showsFocusRing
        self.showsClearButton = showsClearButton
        self.clearTooltip = clearTooltip
        self.onClear = onClear
        self.onSubmit = onSubmit
        self.obsInputId = obsInputId
        self.obsSurface = obsSurface
        self.obsEntityType = obsEntityType
        self.obsEntityId = obsEntityId
        self.obsDebounceMs = obsDebounceMs
        self.externalFocus = externalFocus
        self._lastCommittedValue = State(initialValue: text.wrappedValue)
    }

    private var effectiveFocused: Bool {
        externalFocus?.wrappedValue ?? internalFocus
    }

    @ViewBuilder
    private var textFieldView: some View {
        let regular = size == .regular
        let base = TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(regular ? DS.Font.body : DS.Font.reading)
            .foregroundStyle(DS.Color.ink)
        let focusedField = Group {
            if let externalFocus {
                base.focused(externalFocus)
            } else {
                base.focused($internalFocus)
            }
        }
        if onSubmit != nil || obsInputId?.dsNonEmpty != nil {
            focusedField.onSubmit {
                debounceTask?.cancel()
                debounceTask = nil
                commitInputIfChanged(trigger: "enter", action: "submit")
                onSubmit?()
            }
        } else {
            focusedField
        }
    }

    public var body: some View {
        let regular = size == .regular
        let focused = effectiveFocused
        let shape = RoundedRectangle(cornerRadius: regular ? DS.Radius.r8 : DS.Radius.r12, style: .continuous)
        let borderColor: Color = focused ? (showsFocusRing ? DS.Color.accent : DS.Color.hairline) : .clear
        let clearControlId = (obsInputId?.dsNonEmpty).map { "\($0)_clear" } ?? "input_clear"

        HStack(alignment: .center, spacing: DS.Space.s2) {
            if let icon {
                Reicon(icon, size: regular ? .body : .standard, color: focused ? DS.Color.ink : DS.Color.inkSecondary)
            }
            textFieldView
            if showsClearButton && !text.isEmpty {
                DSIconButton(.xmark, label: "清除输入", tooltip: clearTooltip, layout: .inlineSlot, iconSize: .inline) {
                    debounceTask?.cancel()
                    debounceTask = nil
                    commitInputIfChanged(trigger: "clear_button", action: "clear", explicitText: "")
                    if let onClear { onClear() } else { text = "" }
                }
                .obsControlId(clearControlId)
            }
        }
        .padding(.horizontal, regular ? DS.Space.s3 : DS.Space.s4)
        .frame(height: regular ? DS.Space.listRowMinHeight : DS.Space.s12)
        .background { shape.fill((isHovered && !focused) ? DS.Color.fillSelected : DS.Color.fillHover) }
        .overlay { shape.strokeBorder(borderColor, lineWidth: (focused && showsFocusRing) ? 1.5 : 1.0) }
        .dsTrackHover($isHovered)
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
        .onChange(of: effectiveFocused) { wasFocused, nowFocused in
            if wasFocused && !nowFocused {
                debounceTask?.cancel()
                debounceTask = nil
                commitInputIfChanged(trigger: "blur", action: "commit")
            }
        }
        .onChange(of: text) { _, newValue in
            guard obsInputId?.dsNonEmpty != nil, obsDebounceMs > 0 else { return }
            debounceTask?.cancel()
            debounceTask = nil
            guard newValue != lastCommittedValue else { return }
            let debounceDelay = Duration.milliseconds(obsDebounceMs)
            debounceTask = Task { @MainActor in
                try? await Task.sleep(for: debounceDelay, clock: .suspending)
                guard !Task.isCancelled else { return }
                commitInputIfChanged(trigger: "debounce", action: "commit")
            }
        }
        .onDisappear {
            debounceTask?.cancel()
            debounceTask = nil
        }
    }

    private func commitInputIfChanged(trigger: String, action: String, explicitText: String? = nil) {
        guard let inputId = obsInputId?.dsNonEmpty else { return }
        if trigger != "clear_button", WindowKeyDownMonitor.hasMarkedText(in: NSApp?.keyWindow) {
            return
        }
        let current = explicitText ?? text
        guard current != lastCommittedValue else { return }
        let previous = lastCommittedValue
        lastCommittedValue = current
        let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        let resolvedSurface = obsSurface?.dsNonEmpty ?? envScreen
        let (ctxType, ctxId) = ObsContextHelper.resolveEntity(from: entityContext)
        let resolvedEntityType = obsEntityType.dsNonEmpty ?? ctxType ?? ""
        let resolvedEntityId = obsEntityId.dsNonEmpty ?? ctxId ?? ""
        recorder?.recordInputEvent(
            surface: resolvedSurface,
            fieldName: inputId,
            action: action,
            contentText: current,
            previousText: previous,
            entityType: resolvedEntityType,
            entityId: resolvedEntityId,
            trigger: trigger,
            meta: entityContext.isEmpty ? nil : entityContext
        )
    }
}
