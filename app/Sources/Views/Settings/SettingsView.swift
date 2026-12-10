import AppKit
import IELTSData
import SwiftUI

public struct SettingsView: View {
    private enum RecorderNotice: Equatable {
        case conflict(action: WorkbenchShortcutAction, binding: ShortcutBinding, conflicts: [WorkbenchShortcutAction])
        case rejected(String)
    }

    private let isActive: Bool
    @ObservedObject private var preferences: WorkbenchPreferencesStore
    @State private var recordingAction: WorkbenchShortcutAction?
    @State private var notice: RecorderNotice?
    @Namespace private var accentNamespace

    @MainActor
    public init(isActive: Bool = true, preferences: WorkbenchPreferencesStore? = nil) {
        self.isActive = isActive
        self._preferences = ObservedObject(wrappedValue: preferences ?? .shared)
    }

    public var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: DS.Space.s9) {
                accentSection
                DS.Color.hairline.frame(height: 1)
                shortcutsSection
            }
            .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
            .padding(DS.Space.pageInset)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            DS.Color.canvas
                .contentShape(Rectangle())
                .onTapGesture {
                    if recordingAction != nil { recordingAction = nil }
                }
        }
        .background(
            WindowKeyDownMonitor(isActive: isActive && recordingAction != nil) { event in
                MainActor.assumeIsolated { handleRecordKeyDown(event) }
            }
            .frame(width: 0, height: 0)
        )
        .onChange(of: isActive) { _, active in
            if !active {
                recordingAction = nil
                notice = nil
            }
        }
        .onDisappear {
            recordingAction = nil
            notice = nil
        }
    }

    private var accentSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            Text("口音")
                .font(DS.Font.title)
                .foregroundStyle(DS.Color.ink)

            HStack(alignment: .center, spacing: DS.Space.s4) {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    Text("朗读与音标口音")
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.ink)
                    Text("同步应用于词句朗读、巩固冲刺与本地词典音标")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
                Spacer(minLength: DS.Space.s4)
                FlatTabs(
                    items: ClipSpeechAccent.allCases,
                    selection: $preferences.speechAccent,
                    namespace: accentNamespace,
                    indicatorID: "settings-accent-pill",
                    title: \.displayName
                )
                .fixedSize()
            }
        }
    }

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    Text("快捷键")
                        .font(DS.Font.title)
                        .foregroundStyle(DS.Color.ink)
                    Text("点击右侧键帽录制新按键，同类操作已跨模块合并")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
                Spacer(minLength: DS.Space.s4)
                DSTextButton(
                    "恢复默认",
                    icon: .rotateRight,
                    muted: true,
                    flushRail: .trailing,
                    isDisabled: !preferences.shortcuts.hasCustomizations
                ) {
                    recordingAction = nil
                    notice = nil
                    preferences.resetAllShortcuts()
                }
            }

            if let notice {
                noticeBanner(for: notice)
            }

            VStack(alignment: .leading, spacing: DS.Space.s6) {
                ForEach(ShortcutGroup.allCases) { group in
                    shortcutGroupBlock(group)
                }
            }
        }
    }

    @ViewBuilder
    private func noticeBanner(for notice: RecorderNotice) -> some View {
        switch notice {
        case .conflict(let action, let binding, let conflicts):
            let conflictNames = conflicts.map(\.title).joined(separator: "、")
            DSInlineBanner("「\(binding.displayText)」与「\(conflictNames)」存在冲突", icon: .warning, style: .compact) {
                DSTextButton("交换", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                    if preferences.assignShortcutResolvingConflicts(binding, for: action) {
                        self.notice = nil
                    } else {
                        self.notice = .rejected("该快捷键存在多重冲突，请换用其他按键")
                    }
                }
                DSTextButton("取消", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20) {
                    self.notice = nil
                }
            }
        case .rejected(let message):
            DSInlineBanner(message, icon: .warning, style: .compact) {
                DSIconButton(.xmark, label: "关闭提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline) {
                    self.notice = nil
                }
            }
        }
    }

    private func shortcutGroupBlock(_ group: ShortcutGroup) -> some View {
        let actions = group.actions
        return VStack(alignment: .leading, spacing: DS.Space.s2) {
            Text(group.title)
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.inkSecondary)

            VStack(spacing: 0) {
                ForEach(Array(actions.enumerated()), id: \.element.id) { idx, action in
                    ShortcutSettingRow(
                        action: action,
                        binding: preferences.binding(for: action),
                        isCustomized: preferences.shortcuts.isCustomized(action),
                        isRecording: recordingAction == action,
                        onToggleRecording: {
                            notice = nil
                            recordingAction = (recordingAction == action) ? nil : action
                        },
                        onReset: {
                            if recordingAction == action { recordingAction = nil }
                            notice = nil
                            preferences.resetShortcut(action)
                        }
                    )
                    if idx < actions.count - 1 {
                        DS.Color.hairline.frame(height: 1)
                    }
                }
            }
        }
    }

    private func handleRecordKeyDown(_ event: NSEvent) -> Bool {
        guard let action = recordingAction else { return false }
        if WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
        if event.isARepeat { return true }

        switch WorkbenchPreferencesStore.captureBinding(from: event, for: action) {
        case .ignore:
            return false
        case .cancel:
            recordingAction = nil
            return true
        case .rejected(let message):
            recordingAction = nil
            notice = .rejected(message)
            return true
        case .captured(let candidate):
            recordingAction = nil
            let conflicts = preferences.conflicts(for: candidate, assigningTo: action)
            if conflicts.isEmpty {
                notice = nil
                _ = preferences.setShortcut(candidate, for: action)
            } else {
                notice = .conflict(action: action, binding: candidate, conflicts: conflicts)
            }
            return true
        }
    }
}

private struct ShortcutSettingRow: View {
    let action: WorkbenchShortcutAction
    let binding: ShortcutBinding
    let isCustomized: Bool
    let isRecording: Bool
    let onToggleRecording: () -> Void
    let onReset: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRowHovered = false
    @State private var isPillHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        HStack(alignment: .center, spacing: DS.Space.s4) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                Text(action.title)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.ink)
                    .lineLimit(1)
                Text(action.scopeSummary)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Space.s4)

            HStack(alignment: .center, spacing: DS.Space.s2) {
                if isCustomized {
                    DSIconButton(
                        .rotateRight,
                        label: "恢复「\(action.title)」默认快捷键",
                        tooltip: "恢复默认",
                        layout: .compactSlot,
                        iconSize: .inline,
                        action: onReset
                    )
                    .intentReveal(isVisible: isRowHovered || isRecording)
                }

                DSPressableButton(action: onToggleRecording) { isPressed in
                    let fill: Color = {
                        if isRecording { return DS.Color.accentTint }
                        if isPressed { return DS.Color.fillPressed }
                        return isPillHovered ? DS.Color.fillSelected : DS.Color.fillHover
                    }()
                    let borderColor: Color = isRecording ? DS.Color.accent : DS.Color.hairline
                    let borderWidth: CGFloat = isRecording ? 1.5 : 1

                    Text(isRecording ? "按下按键…" : binding.displayText)
                        .font(isRecording ? DS.Font.bodyStrong : DS.Font.bodyStrongTabular)
                        .foregroundStyle(isRecording ? DS.Color.accent : DS.Color.ink)
                        .lineLimit(1)
                        .padding(.horizontal, DS.Space.s3)
                        .frame(minWidth: 72, minHeight: DS.Space.buttonHeight)
                        .background(shape.fill(fill))
                        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
                        .contentShape(shape)
                        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isPillHovered)
                }
                .dsTrackHover($isPillHovered)
                .accessibilityLabel(isRecording ? "正在录制「\(action.title)」快捷键" : "\(action.title)，当前快捷键 \(binding.displayText)")
            }
            .fixedSize()
        }
        .padding(.vertical, DS.Space.s2)
        .frame(minHeight: DS.Space.listRowMinHeight)
        .dsTrackHover($isRowHovered)
    }
}
