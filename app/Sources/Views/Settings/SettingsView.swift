import AppKit
import IELTSData
import SwiftUI

public struct SettingsView: View {
    private enum RecorderNotice: Equatable {
        case conflict(action: WorkbenchShortcutAction, binding: ShortcutBinding, conflicts: [WorkbenchShortcutAction])
        case rejected(action: WorkbenchShortcutAction, message: String)
        case applied(message: String, undoConfiguration: WorkbenchShortcutConfiguration?)
        case info(String)
    }

    private let isActive: Bool
    private let explicitObservabilityRecorder: ObservabilityRecorder?
    @ObservedObject private var preferences: WorkbenchPreferencesStore
    @State private var recordingAction: WorkbenchShortcutAction?
    @State private var notice: RecorderNotice?
    @State private var noticeDismissTask: Task<Void, Never>?
    @State private var showShortcutRules = false
    @Namespace private var accentNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var envObservabilityRecorder

    @MainActor
    public init(
        isActive: Bool = true, preferences: WorkbenchPreferencesStore? = nil,
        observabilityRecorder: ObservabilityRecorder? = nil
    ) {
        self.isActive = isActive
        self.explicitObservabilityRecorder = observabilityRecorder
        self._preferences = ObservedObject(wrappedValue: preferences ?? .shared)
    }

    private var resolvedRecorder: ObservabilityRecorder? {
        explicitObservabilityRecorder ?? envObservabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
    }
    private var customizedCount: Int { preferences.shortcuts.overrides.count }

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
                    if let active = recordingAction {
                        recordingAction = nil
                        resolvedRecorder?.recordClick(
                            controlId: "settings_canvas_cancel_recording",
                            surface: "settings",
                            entityType: "shortcut",
                            entityId: active.rawValue,
                            meta: ["action": "shortcut_record_cancel", "trigger": "canvas_tap"]
                        )
                        resolvedRecorder?.recordUIEvent(
                            type: .settingsChange, entityType: "shortcut", entityId: active.rawValue,
                            meta: ["action": "shortcut_record_cancel", "trigger": "canvas_tap"],
                            surface: "settings", controlId: "settings_canvas_cancel_recording"
                        )
                    }
                }
        }
        .background(
            WindowKeyDownMonitor(isActive: isActive && recordingAction != nil) { event in
                MainActor.assumeIsolated { handleRecordKeyDown(event) }
            }
            .frame(width: 0, height: 0)
        )
        .obsScreen("settings")
        .onChange(of: preferences.speechAccent) { previous, next in
            guard isActive else { return }
            let traceSpan = resolvedRecorder?.startTrace(
                name: "settings_speech_accent_change", kind: .userAction,
                attributes: ["accent": next.rawValue, "previous_accent": previous.rawValue],
                persistPerfSample: false
            )
            ObsTraceScope.withTrace(traceSpan?.context) {
                resolvedRecorder?.recordOptimisticUpdate(
                    action: "speech_accent_change", entityType: "settings", entityId: next.rawValue,
                    outcome: .committed, durationMs: 0
                )
                resolvedRecorder?.recordUIEvent(
                    type: .settingsChange, entityType: "settings", entityId: "speech_accent",
                    meta: ["accent": next.rawValue, "previous_accent": previous.rawValue],
                    surface: "settings", controlId: "settings_speech_accent"
                )
                resolvedRecorder?.recordInputEvent(
                    surface: "settings", fieldName: "speech_accent", action: "change",
                    contentText: next.rawValue, previousText: previous.rawValue,
                    entityType: "settings", entityId: "speech_accent", trigger: "tab", outcome: "committed"
                )
            }
            _ = traceSpan?.end(status: .ok)
        }
        .onChange(of: isActive) { _, active in
            if !active {
                recordingAction = nil
                clearNotice()
            }
        }
        .onDisappear {
            recordingAction = nil
            clearNotice()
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
                    Text("同步应用于词句朗读、巩固冲刺与本地词典音标（当前 \(preferences.speechAccent.rawValue)）")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DS.Space.s4)
                FlatTabs(
                    items: ClipSpeechAccent.allCases,
                    selection: $preferences.speechAccent,
                    namespace: accentNamespace,
                    indicatorID: "settings-accent-pill",
                    tooltip: Self.accentTooltip,
                    title: \.displayName
                )
                .obsControlId("settings_speech_accent")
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
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    if customizedCount > 0 {
                        Text("已改 \(customizedCount) 项")
                            .font(DS.Font.bodyTabular)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .fixedSize()
                    }
                    DSTextButton(
                        "恢复默认",
                        icon: .rotateRight,
                        muted: true,
                        flushRail: .trailing,
                        isDisabled: !preferences.shortcuts.hasCustomizations,
                        tooltip: customizedCount > 0 ? "将全部 \(customizedCount) 项自定义键位恢复为默认" : "当前均使用默认快捷键"
                    ) {
                        let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                        let previous = preferences.shortcuts
                        let prevCount = previous.overrides.count
                        recordingAction = nil
                        preferences.resetAllShortcuts()
                        let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                        resolvedRecorder?.recordOptimisticUpdate(
                            action: "shortcut_reset_all", entityType: "shortcut", entityId: "all",
                            outcome: .committed, durationMs: ms, extra: ["count": "\(prevCount)"]
                        )
                        resolvedRecorder?.recordUIEvent(
                            type: .settingsChange, entityType: "shortcut", entityId: "all",
                            meta: ["action": "shortcut_reset_all", "count": "\(prevCount)"],
                            surface: "settings", controlId: "settings_shortcut_reset_all"
                        )
                        resolvedRecorder?.recordInputEvent(
                            surface: "settings", fieldName: "shortcut_binding", action: "reset_all",
                            contentText: "defaults", previousText: "\(prevCount)_overrides",
                            entityType: "shortcut", entityId: "all", trigger: "reset_all_button",
                            outcome: "committed", meta: ["count": "\(prevCount)"]
                        )
                        setNotice(.applied(message: "已恢复全部默认快捷键", undoConfiguration: previous), autoDismissSeconds: 6.0)
                    }
                    .obsControlId("settings_shortcut_reset_all")
                }
                .fixedSize()
            }

            if let activeRecording = recordingAction {
                recordingGuidanceBanner(for: activeRecording)
                    .transition(reduceMotion ? .identity : .opacity)
            } else if let notice {
                noticeBanner(for: notice)
                    .transition(reduceMotion ? .identity : .opacity)
            }

            VStack(alignment: .leading, spacing: DS.Space.s6) {
                ForEach(ShortcutGroup.allCases) { group in
                    shortcutGroupBlock(group)
                }
            }

            DSInlineDisclosure("键位规则说明", isExpanded: $showShortcutRules) {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    Text("正在输入文本时，单键操作会自动配合 ⌘ 或 ⌥ 触发，避免干扰正常打字。")
                    Text("不同场景（例如听力复盘与词句巩固）允许复用同一按键；仅同场景冲突时会提示交换。")
                    Text("⌘1–4、⌘,、⌘R 及系统复制粘贴等快捷键保留为固定键位，不可覆盖。")
                }
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                .padding(.top, DS.Space.s1)
            }
            .obsControlId("settings_shortcut_rules_disclosure")
            .onChange(of: showShortcutRules) { _, expanded in
                resolvedRecorder?.recordUIEvent(
                    type: .settingsChange, entityType: "settings", entityId: "shortcut_rules_disclosure",
                    meta: ["action": "disclosure_toggle", "expanded": expanded ? "1" : "0"],
                    surface: "settings", controlId: "settings_shortcut_rules_disclosure"
                )
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: recordingAction)
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: notice)
    }

    private func recordingGuidanceBanner(for action: WorkbenchShortcutAction) -> some View {
        let message = action.requiresTypingSafeBinding
            ? "正在录制「\(action.title)」：输入文本时也会生效，请按 ⌘/⌥/⌃ 组合键、Tab 或功能键（Esc 取消）"
            : "正在录制「\(action.title)」：请直接按下新的快捷键（按 Esc 取消）"
        return DSInlineBanner(message, icon: .infoCircle3, style: .compact) {
            DSTextButton("取消", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20) {
                recordingAction = nil
                resolvedRecorder?.recordUIEvent(
                    type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                    meta: ["action": "shortcut_record_cancel", "trigger": "banner_button"],
                    surface: "settings", controlId: "shortcut_record_cancel"
                )
            }
            .obsControlId("shortcut_record_cancel")
        }
    }

    private var dismissNoticeButton: some View {
        DSIconButton(.xmark, label: "关闭提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline, action: clearNotice)
            .obsControlId("settings_notice_dismiss")
    }

    @ViewBuilder
    private func noticeBanner(for notice: RecorderNotice) -> some View {
        switch notice {
        case .conflict(let action, let binding, let conflicts):
            let conflictNames = conflicts.map(\.title).joined(separator: "、")
            DSInlineBanner("「\(binding.displayText)」与「\(conflictNames)」存在冲突", icon: .warning, style: .compact) {
                DSTextButton("交换", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                    let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                    let previous = preferences.shortcuts
                    let previousBinding = previous.binding(for: action).displayText
                    let ok = preferences.assignShortcutResolvingConflicts(binding, for: action)
                    let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                    let conflictIds = conflicts.map(\.rawValue).joined(separator: ",")
                    if ok {
                        resolvedRecorder?.recordOptimisticUpdate(
                            action: "shortcut_swap", entityType: "shortcut", entityId: action.rawValue,
                            outcome: .committed, durationMs: ms, extra: ["binding": binding.displayText]
                        )
                        resolvedRecorder?.recordUIEvent(
                            type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                            meta: [
                                "action": "shortcut_swap",
                                "binding": binding.displayText,
                                "previous_binding": previousBinding,
                                "conflicts": conflictIds,
                            ],
                            surface: "settings", controlId: "shortcut_conflict_swap"
                        )
                        resolvedRecorder?.recordInputEvent(
                            surface: "settings", fieldName: "shortcut_binding", action: "swap",
                            contentText: binding.displayText, previousText: previousBinding,
                            entityType: "shortcut", entityId: action.rawValue,
                            trigger: "conflict_swap", outcome: "committed",
                            meta: ["conflicts": conflictIds]
                        )
                        setNotice(
                            .applied(message: "已将「\(action.title)」设为 \(binding.displayText) 并调整冲突键位", undoConfiguration: previous),
                            autoDismissSeconds: 6.0
                        )
                    } else {
                        resolvedRecorder?.recordOptimisticUpdate(
                            action: "shortcut_swap", entityType: "shortcut", entityId: action.rawValue,
                            outcome: .rolledBack, durationMs: ms, errorCategory: .validation, errorMessage: "multi_conflict"
                        )
                        resolvedRecorder?.recordInputEvent(
                            surface: "settings", fieldName: "shortcut_binding", action: "swap",
                            contentText: binding.displayText, previousText: previousBinding,
                            entityType: "shortcut", entityId: action.rawValue,
                            trigger: "conflict_swap", outcome: "rejected",
                            meta: ["conflicts": conflictIds, "reason": "multi_conflict"]
                        )
                        setNotice(.rejected(action: action, message: "该快捷键存在多重冲突，请换用其他按键"))
                    }
                }
                .obsControlId("shortcut_conflict_swap")
                DSTextButton("取消", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20) {
                    resolvedRecorder?.recordUIEvent(
                        type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                        meta: ["action": "shortcut_conflict_cancel", "binding": binding.displayText],
                        surface: "settings", controlId: "shortcut_conflict_cancel"
                    )
                    clearNotice()
                }
                .obsControlId("shortcut_conflict_cancel")
            }
        case .rejected(let action, let message):
            DSInlineBanner(message, icon: .warning, style: .compact) {
                DSTextButton("重新录制", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                    clearNotice()
                    recordingAction = action
                    resolvedRecorder?.recordUIEvent(
                        type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                        meta: [
                            "action": "shortcut_record_start",
                            "trigger": "rerecord_button",
                            "current_binding": preferences.binding(for: action).displayText,
                        ],
                        surface: "settings", controlId: "shortcut_rerecord"
                    )
                }
                .obsControlId("shortcut_rerecord")
                dismissNoticeButton
            }
        case .applied(let message, let undoConfiguration):
            DSInlineBanner(message, icon: .check, style: .compact) {
                if let undoConfiguration {
                    DSTextButton("撤销", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                        restoreShortcutConfiguration(undoConfiguration)
                    }
                    .obsControlId("shortcut_undo")
                }
                dismissNoticeButton
            }
        case .info(let message):
            DSInlineBanner(message, icon: .infoCircle3, style: .compact) { dismissNoticeButton }
        }
    }

    private func shortcutGroupBlock(_ group: ShortcutGroup) -> some View {
        let actions = group.actions
        return VStack(alignment: .leading, spacing: DS.Space.s2) {
            Text(group.title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
            VStack(spacing: 0) {
                ForEach(Array(actions.enumerated()), id: \.element.id) { idx, action in
                    ShortcutSettingRow(
                        action: action,
                        binding: preferences.binding(for: action),
                        isCustomized: preferences.shortcuts.isCustomized(action),
                        isRecording: recordingAction == action,
                        onToggleRecording: {
                            clearNotice()
                            if recordingAction == action {
                                recordingAction = nil
                                resolvedRecorder?.recordUIEvent(
                                    type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                                    meta: ["action": "shortcut_record_cancel", "trigger": "pill_toggle"],
                                    surface: "settings", controlId: "shortcut_record_\(action.rawValue)"
                                )
                            } else {
                                recordingAction = action
                                resolvedRecorder?.recordUIEvent(
                                    type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                                    meta: [
                                        "action": "shortcut_record_start",
                                        "trigger": "pill_toggle",
                                        "current_binding": preferences.binding(for: action).displayText,
                                    ],
                                    surface: "settings", controlId: "shortcut_record_\(action.rawValue)"
                                )
                            }
                        },
                        onReset: {
                            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                            let previous = preferences.shortcuts
                            let previousBinding = previous.binding(for: action).displayText
                            if recordingAction == action { recordingAction = nil }
                            preferences.resetShortcut(action)
                            let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                            resolvedRecorder?.recordOptimisticUpdate(
                                action: "shortcut_reset", entityType: "shortcut", entityId: action.rawValue,
                                outcome: .committed, durationMs: ms
                            )
                            resolvedRecorder?.recordUIEvent(
                                type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                                meta: [
                                    "action": "shortcut_reset",
                                    "binding": action.defaultBinding.displayText,
                                    "previous_binding": previousBinding,
                                ],
                                surface: "settings", controlId: "shortcut_reset_\(action.rawValue)"
                            )
                            resolvedRecorder?.recordInputEvent(
                                surface: "settings", fieldName: "shortcut_binding", action: "reset",
                                contentText: action.defaultBinding.displayText, previousText: previousBinding,
                                entityType: "shortcut", entityId: action.rawValue,
                                trigger: "reset_button", outcome: "committed"
                            )
                            setNotice(
                                .applied(message: "已恢复「\(action.title)」为默认 \(action.defaultBinding.displayText)", undoConfiguration: previous),
                                autoDismissSeconds: 5.0
                            )
                        }
                    )
                    .equatable()
                    if idx < actions.count - 1 { DS.Color.hairline.frame(height: 1) }
                }
            }
        }
    }

    private func handleRecordKeyDown(_ event: NSEvent) -> Bool {
        guard let action = recordingAction else { return false }
        if WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
        if event.isARepeat { return true }

        let captureResult = WorkbenchPreferencesStore.captureBinding(from: event, for: action)
        if case .ignore = captureResult { return false }
        let traceSpan = resolvedRecorder?.startTrace(
            name: "settings_shortcut_record", kind: .userAction,
            attributes: ["action": action.rawValue], persistPerfSample: false
        )
        defer { _ = traceSpan?.end(status: .ok) }
        return ObsTraceScope.withTrace(traceSpan?.context) {
            switch captureResult {
            case .ignore:
                return false
            case .cancel:
            recordingAction = nil
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "shortcut_record_cancel", surface: "settings", event: event,
                meta: ["target_action": action.rawValue]
            )
            resolvedRecorder?.recordUIEvent(
                type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                meta: ["action": "shortcut_record_cancel", "trigger": "escape"],
                surface: "settings", controlId: "shortcut_record_cancel"
            )
            return true
        case .rejected(let message):
            let previousBinding = preferences.binding(for: action).displayText
            let attemptedCombo = WindowKeyDownMonitor.normalizedKeyCombo(for: event)
            recordingAction = nil
            resolvedRecorder?.recordErrorAndRecovery(
                category: .validation, source: "settings_shortcut", code: "shortcut_rejected", message: message
            )
            resolvedRecorder?.recordInputEvent(
                surface: "settings", fieldName: "shortcut_binding", action: "rejected",
                contentText: attemptedCombo, previousText: previousBinding,
                entityType: "shortcut", entityId: action.rawValue,
                trigger: "key_record", outcome: "rejected", meta: ["reason": message]
            )
            setNotice(.rejected(action: action, message: message))
            return true
        case .captured(let candidate):
            let previousBinding = preferences.binding(for: action).displayText
            recordingAction = nil
            if candidate == preferences.binding(for: action) {
                resolvedRecorder?.recordUIEvent(
                    type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                    meta: ["action": "shortcut_unchanged", "binding": candidate.displayText],
                    surface: "settings", controlId: "shortcut_record_\(action.rawValue)"
                )
                setNotice(.info("「\(action.title)」当前已是 \(candidate.displayText)"), autoDismissSeconds: 3.0)
                return true
            }
            let conflicts = preferences.conflicts(for: candidate, assigningTo: action)
            if conflicts.isEmpty {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let previous = preferences.shortcuts
                let ok = preferences.setShortcut(candidate, for: action)
                let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                if ok {
                    resolvedRecorder?.recordOptimisticUpdate(
                        action: "shortcut_assign", entityType: "shortcut", entityId: action.rawValue,
                        outcome: .committed, durationMs: ms, extra: ["binding": candidate.displayText]
                    )
                    resolvedRecorder?.recordUIEvent(
                        type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                        meta: [
                            "action": "shortcut_assign",
                            "binding": candidate.displayText,
                            "previous_binding": previousBinding,
                        ],
                        surface: "settings", controlId: "shortcut_record_\(action.rawValue)"
                    )
                    resolvedRecorder?.recordInputEvent(
                        surface: "settings", fieldName: "shortcut_binding", action: "assign",
                        contentText: candidate.displayText, previousText: previousBinding,
                        entityType: "shortcut", entityId: action.rawValue,
                        trigger: "key_record", outcome: "committed"
                    )
                    setNotice(
                        .applied(message: "已将「\(action.title)」设为 \(candidate.displayText)", undoConfiguration: previous),
                        autoDismissSeconds: 5.0
                    )
                } else {
                    resolvedRecorder?.recordOptimisticUpdate(
                        action: "shortcut_assign", entityType: "shortcut", entityId: action.rawValue,
                        outcome: .rolledBack, durationMs: ms, errorCategory: .validation, errorMessage: "apply_failed"
                    )
                    resolvedRecorder?.recordInputEvent(
                        surface: "settings", fieldName: "shortcut_binding", action: "assign",
                        contentText: candidate.displayText, previousText: previousBinding,
                        entityType: "shortcut", entityId: action.rawValue,
                        trigger: "key_record", outcome: "rejected", meta: ["reason": "apply_failed"]
                    )
                    setNotice(.rejected(action: action, message: "未能应用该按键，请重试或换用其他按键"))
                }
            } else {
                let conflictIds = conflicts.map(\.rawValue).joined(separator: ",")
                resolvedRecorder?.recordUIEvent(
                    type: .settingsChange, entityType: "shortcut", entityId: action.rawValue,
                    meta: [
                        "action": "shortcut_conflict",
                        "candidate_binding": candidate.displayText,
                        "previous_binding": previousBinding,
                        "conflicts": conflictIds,
                    ],
                    surface: "settings", controlId: "shortcut_conflict"
                )
                resolvedRecorder?.recordInputEvent(
                    surface: "settings", fieldName: "shortcut_binding", action: "conflict",
                    contentText: candidate.displayText, previousText: previousBinding,
                    entityType: "shortcut", entityId: action.rawValue,
                    trigger: "key_record", outcome: "conflict",
                    meta: ["conflicts": conflictIds]
                )
                setNotice(.conflict(action: action, binding: candidate, conflicts: conflicts))
            }
            return true
        }
        }
    }

    private func restoreShortcutConfiguration(_ target: WorkbenchShortcutConfiguration) {
        let traceSpan = resolvedRecorder?.startTrace(
            name: "settings_shortcut_undo", kind: .userAction, persistPerfSample: false
        )
        defer { _ = traceSpan?.end(status: .ok) }
        ObsTraceScope.withTrace(traceSpan?.context) {
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let previousCount = preferences.shortcuts.overrides.count
        recordingAction = nil
        preferences.resetAllShortcuts()
        let desired = WorkbenchShortcutAction.allCases.compactMap { action -> (WorkbenchShortcutAction, ShortcutBinding)? in
            guard target.isCustomized(action) else { return nil }
            return (action, target.binding(for: action))
        }
        var remaining = desired
        for _ in 0..<2 where !remaining.isEmpty {
            var deferred: [(WorkbenchShortcutAction, ShortcutBinding)] = []
            for (action, binding) in remaining {
                if !preferences.setShortcut(binding, for: action) {
                    deferred.append((action, binding))
                }
            }
            remaining = deferred
        }
        for (action, binding) in remaining {
            _ = preferences.assignShortcutResolvingConflicts(binding, for: action)
        }
        let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
        let matched = preferences.shortcuts == target
        let nextCount = preferences.shortcuts.overrides.count
        resolvedRecorder?.recordOptimisticUpdate(
            action: "shortcut_undo", entityType: "shortcut", entityId: "all",
            outcome: matched ? .committed : .superseded, durationMs: ms
        )
        resolvedRecorder?.recordUIEvent(
            type: .settingsChange, entityType: "shortcut", entityId: "all",
            meta: ["action": "shortcut_undo", "matched": matched ? "1" : "0"],
            surface: "settings", controlId: "shortcut_undo"
        )
        resolvedRecorder?.recordInputEvent(
            surface: "settings", fieldName: "shortcut_binding", action: "undo",
            contentText: "\(nextCount)_overrides", previousText: "\(previousCount)_overrides",
            entityType: "shortcut", entityId: "all",
            trigger: "undo_button", outcome: matched ? "committed" : "superseded"
        )
        if matched {
            setNotice(.info("已撤销上次快捷键修改"), autoDismissSeconds: 3.0)
        } else {
            setNotice(.info("已尽可能恢复原快捷键配置"), autoDismissSeconds: 4.0)
        }
        }
    }

    private func setNotice(_ next: RecorderNotice, autoDismissSeconds: Double? = nil) {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        notice = next
        guard let seconds = autoDismissSeconds, seconds > 0 else { return }
        let delayNs = UInt64(seconds * 1_000_000_000)
        noticeDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, notice == next else { return }
            notice = nil
            noticeDismissTask = nil
        }
    }

    private func clearNotice() {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        if notice != nil { notice = nil }
    }

    private static func accentTooltip(for accent: ClipSpeechAccent) -> String {
        switch accent {
        case .british: "英式发音与 IPA 音标（en-GB）"
        case .american: "美式发音与 IPA 音标（en-US）"
        case .australian: "澳式发音与音标（en-AU）"
        }
    }
}

private struct ShortcutSettingRow: View, Equatable {
    let action: WorkbenchShortcutAction
    let binding: ShortcutBinding
    let isCustomized: Bool
    let isRecording: Bool
    let onToggleRecording: () -> Void
    let onReset: () -> Void

    static func == (lhs: ShortcutSettingRow, rhs: ShortcutSettingRow) -> Bool {
        lhs.action == rhs.action && lhs.binding == rhs.binding
            && lhs.isCustomized == rhs.isCustomized && lhs.isRecording == rhs.isRecording
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRowHovered = false
    @State private var isPillHovered = false

    private var pillTooltip: String {
        if isRecording { return "按下目标按键完成录制，按 Esc 取消" }
        var parts = ["点击修改「\(action.title)」快捷键"]
        if isCustomized { parts.append("默认 \(action.defaultBinding.displayText)") }
        if action.requiresTypingSafeBinding { parts.append("输入时生效，需组合键或 Tab/功能键") }
        return parts.joined(separator: " · ")
    }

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
                    .truncationMode(.tail)
            }

            Spacer(minLength: DS.Space.s4)

            HStack(alignment: .center, spacing: DS.Space.s2) {
                if isCustomized {
                    DSIconButton(
                        .rotateRight,
                        label: "恢复「\(action.title)」默认快捷键",
                        tooltip: "恢复默认（\(action.defaultBinding.displayText)）",
                        layout: .compactSlot,
                        iconSize: .inline,
                        action: onReset
                    )
                    .obsControlId("shortcut_reset_\(action.rawValue)")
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

                    HStack(spacing: DS.Space.s1) {
                        if isCustomized && !isRecording {
                            Circle()
                                .fill(DS.Color.accent)
                                .frame(width: DS.Space.s1, height: DS.Space.s1)
                        }
                        Text(isRecording ? "按下按键…" : binding.displayText)
                            .font(isRecording ? DS.Font.bodyStrong : DS.Font.bodyStrongTabular)
                            .foregroundStyle(isRecording ? DS.Color.accent : DS.Color.ink)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, DS.Space.s3)
                    .frame(minWidth: 96, minHeight: DS.Space.buttonHeight)
                    .background(shape.fill(fill))
                    .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
                    .contentShape(shape)
                    .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isPillHovered)
                }
                .obsControlId("shortcut_record_\(action.rawValue)")
                .obsEntityContext(["shortcut_action": action.rawValue, "is_recording": isRecording ? "1" : "0"])
                .dsTrackHover($isPillHovered)
                .help(pillTooltip)
                .accessibilityLabel(isRecording ? "正在录制「\(action.title)」快捷键" : "\(action.title)，当前快捷键 \(binding.displayText)")
            }
            .fixedSize()
        }
        .padding(.vertical, DS.Space.s2)
        .frame(minHeight: DS.Space.listRowMinHeight)
        .dsTrackHover($isRowHovered)
    }
}
