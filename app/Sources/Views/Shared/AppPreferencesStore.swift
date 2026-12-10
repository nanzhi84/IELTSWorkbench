import AppKit
import Foundation
import IELTSData
import SwiftUI

public enum ShortcutCaptureOutcome: Equatable, Sendable {
    case cancel
    case ignore
    case rejected(String)
    case captured(ShortcutBinding)
}

@MainActor
public final class WorkbenchPreferencesStore: ObservableObject {
    public static let shared = WorkbenchPreferencesStore()

    private let userDefaults: UserDefaults

    @Published public var speechAccent: ClipSpeechAccent {
        didSet {
            guard oldValue != speechAccent else { return }
            userDefaults.set(speechAccent.rawValue, forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey)
        }
    }

    @Published public private(set) var shortcuts: WorkbenchShortcutConfiguration {
        didSet {
            guard oldValue != shortcuts else { return }
            persistShortcuts()
        }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let rawAccent = userDefaults.string(forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey) ?? ""
        self.speechAccent = ClipSpeechAccent(rawValue: rawAccent) ?? .british
        if let rawData = userDefaults.data(forKey: WorkbenchPreferencesKeys.shortcutsDefaultsKey) {
            self.shortcuts = WorkbenchShortcutConfiguration.decodeJSONData(rawData)
        } else {
            self.shortcuts = .default
        }
    }

    private func persistShortcuts() {
        if !shortcuts.hasCustomizations {
            userDefaults.removeObject(forKey: WorkbenchPreferencesKeys.shortcutsDefaultsKey)
        } else if let encoded = shortcuts.encodeJSONData() {
            userDefaults.set(encoded, forKey: WorkbenchPreferencesKeys.shortcutsDefaultsKey)
        }
    }

    public func binding(for action: WorkbenchShortcutAction) -> ShortcutBinding {
        shortcuts.binding(for: action)
    }

    public func displayText(for action: WorkbenchShortcutAction) -> String {
        shortcuts.binding(for: action).displayText
    }

    public func conflicts(for candidate: ShortcutBinding, assigningTo action: WorkbenchShortcutAction) -> [WorkbenchShortcutAction] {
        shortcuts.conflicts(for: candidate, assigningTo: action)
    }

    @discardableResult
    public func setShortcut(_ binding: ShortcutBinding, for action: WorkbenchShortcutAction) -> Bool {
        guard action.allowsBinding(binding),
              shortcuts.conflicts(for: binding, assigningTo: action).isEmpty
        else { return false }
        var next = shortcuts
        next.setBinding(binding, for: action)
        shortcuts = next
        return true
    }

    @discardableResult
    public func assignShortcutResolvingConflicts(_ binding: ShortcutBinding, for action: WorkbenchShortcutAction) -> Bool {
        var next = shortcuts
        guard next.assignResolvingConflicts(binding, for: action) else { return false }
        shortcuts = next
        return true
    }

    public func resetShortcut(_ action: WorkbenchShortcutAction) {
        var next = shortcuts
        next.reset(action)
        shortcuts = next
    }

    public func resetAllShortcuts() {
        guard shortcuts.hasCustomizations else { return }
        var next = shortcuts
        next.resetAll()
        shortcuts = next
    }

    public static func modifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        let relevant = flags.intersection([.command, .option, .control, .shift])
        var result: ShortcutModifiers = []
        if relevant.contains(.control) { result.insert(.control) }
        if relevant.contains(.option) { result.insert(.option) }
        if relevant.contains(.shift) { result.insert(.shift) }
        if relevant.contains(.command) { result.insert(.command) }
        return result
    }

    public static func normalizedKeyCode(from event: NSEvent) -> UInt16 {
        if event.charactersIgnoringModifiers == "\u{19}" {
            return ShortcutBinding.KeyCode.tab
        }
        return ShortcutBinding.canonicalKeyCode(event.keyCode)
    }

    public static func captureBinding(
        from event: NSEvent,
        for action: WorkbenchShortcutAction? = nil
    ) -> ShortcutCaptureOutcome {
        let keyCode = normalizedKeyCode(from: event)
        let mods = modifiers(from: event.modifierFlags)
        if ShortcutBinding.KeyCode.modifierOnlyKeyCodes.contains(keyCode) {
            return .ignore
        }
        if keyCode == ShortcutBinding.KeyCode.escape && mods.isEmpty {
            return .cancel
        }
        guard ShortcutBinding.isSupportedKeyCode(keyCode) else {
            return .rejected("暂不支持绑定该按键，请改用字母、数字、方向键或功能键")
        }
        let binding = ShortcutBinding(keyCode: keyCode, modifiers: mods)
        if binding.isReservedSystemShortcut {
            return .rejected("「\(binding.displayText)」为系统或导航保留快捷键，请改用其他按键")
        }
        if let action, !action.allowsBinding(binding) {
            return .rejected("「\(action.title)」在输入文本时也会生效，请改用 ⌘/⌥/⌃ 组合键、Tab 或功能键")
        }
        return .captured(binding)
    }

    public func matches(_ action: WorkbenchShortcutAction, event: NSEvent) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        return binding(for: action).matches(keyCode: code, modifiers: mods)
    }

    public func matchesCancel(_ event: NSEvent, isTextInputFocused: Bool = false) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        if code == ShortcutBinding.KeyCode.escape && mods.isEmpty {
            return true
        }
        let cancelBinding = binding(for: .cancelOrBack)
        if isTextInputFocused && !cancelBinding.isSafeWhileTyping {
            return false
        }
        return cancelBinding.matches(keyCode: code, modifiers: mods)
    }

    public func matchesReplayAudio(
        _ event: NSEvent,
        isTextInputFocused: Bool,
        requireCommandForBareKey: Bool = false
    ) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let replay = binding(for: .replayAudio)
        return replay.matchesWithCommandCompanion(
            keyCode: code,
            modifiers: mods,
            requireCommandForBareKey: isTextInputFocused || requireCommandForBareKey
        )
    }

    public func matchesReplaySentence(_ event: NSEvent) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let termBinding = binding(for: .replayAudio).commandCompanionBinding
        return termBinding.shiftCompanionBinding.matches(keyCode: code, modifiers: mods)
    }

    public func matchesRevealAnswer(_ event: NSEvent, isTypingPrompt: Bool) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        return binding(for: .revealAnswer).matchesWithOptionCompanion(
            keyCode: code,
            modifiers: mods,
            requireOptionForBareKey: isTypingPrompt
        )
    }

    public func matchesBlankSwitch(_ event: NSEvent, isTextInputFocused: Bool = false) -> (matched: Bool, backward: Bool) {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let forward = binding(for: .switchBlank)
        if isTextInputFocused && !forward.isSafeWhileTyping {
            return (false, false)
        }
        if forward.matches(keyCode: code, modifiers: mods) {
            return (true, false)
        }
        if !forward.modifiers.contains(.shift), forward.shiftCompanionBinding.matches(keyCode: code, modifiers: mods) {
            return (true, true)
        }
        return (false, false)
    }

    public func matchesShowHint(_ event: NSEvent, isTextInputFocused: Bool) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let hint = binding(for: .showHint)
        if isTextInputFocused && !hint.isSafeWhileTyping {
            return hint.optionCompanionBinding.matches(keyCode: code, modifiers: mods)
        }
        return hint.matches(keyCode: code, modifiers: mods)
    }

    public func matchesConfirmOrAdvance(_ event: NSEvent, isTextInputFocused: Bool) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let confirm = binding(for: .confirmOrAdvance)
        if isTextInputFocused && !confirm.isSafeWhileTyping {
            return false
        }
        return confirm.matches(keyCode: code, modifiers: mods)
    }

    public func matchesSecondarySpaceAdvance(_ event: NSEvent, in scope: ShortcutScope) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        let space = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space)
        guard space.matches(keyCode: code, modifiers: mods) else { return false }
        guard binding(for: .confirmOrAdvance) == WorkbenchShortcutAction.confirmOrAdvance.defaultBinding else {
            return false
        }
        let guardedActions: [WorkbenchShortcutAction] = switch scope {
        case .clipsSprint: [.replayAudio, .recallMissed, .recallPassed, .cancelOrBack]
        case .verificationCloze, .verificationSpoken: [.replayAudio, .cancelOrBack]
        default: []
        }
        return !guardedActions.contains { $0.effectiveBindings(for: binding(for: $0), in: scope).contains(space) }
    }
}
