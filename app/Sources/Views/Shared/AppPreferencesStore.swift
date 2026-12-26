import AppKit
import Foundation
import IELTSData
import SwiftUI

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

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let rawAccent = userDefaults.string(forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey) ?? ""
        self.speechAccent = ClipSpeechAccent(rawValue: rawAccent) ?? .british
    }

    public func binding(for action: WorkbenchShortcutAction) -> ShortcutBinding {
        action.binding
    }

    public func displayText(for action: WorkbenchShortcutAction) -> String {
        action.binding.displayText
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

    public func matches(_ action: WorkbenchShortcutAction, event: NSEvent) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        return binding(for: action).matches(keyCode: code, modifiers: mods)
    }

    public func matchesCancel(_ event: NSEvent, isTextInputFocused: Bool = false) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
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
        if forward.shiftCompanionBinding.matches(keyCode: code, modifiers: mods) {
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

    public func matchesSecondarySpaceAdvance(_ event: NSEvent) -> Bool {
        let code = Self.normalizedKeyCode(from: event)
        let mods = Self.modifiers(from: event.modifierFlags)
        return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space).matches(keyCode: code, modifiers: mods)
    }
}
