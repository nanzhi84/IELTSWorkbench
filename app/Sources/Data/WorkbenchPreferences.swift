import Foundation

public enum WorkbenchPreferencesKeys {
    public static let speechAccentDefaultsKey = "ielts.workbench.clips.speechAccent"
}

public struct ShortcutModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue & 0x0F }

    public static let control = ShortcutModifiers(rawValue: 1 << 0)
    public static let option = ShortcutModifiers(rawValue: 1 << 1)
    public static let shift = ShortcutModifiers(rawValue: 1 << 2)
    public static let command = ShortcutModifiers(rawValue: 1 << 3)

    public var hasNonShiftModifier: Bool { !intersection([.command, .option, .control]).isEmpty }
    public var symbolPrefix: String {
        var out = ""
        if contains(.control) { out.append("⌃") }
        if contains(.option) { out.append("⌥") }
        if contains(.shift) { out.append("⇧") }
        if contains(.command) { out.append("⌘") }
        return out
    }
}

public struct ShortcutBinding: Hashable, Sendable {
    public enum KeyCode {
        public static let keyD: UInt16 = 2, keyF: UInt16 = 3, keyE: UInt16 = 14, keyR: UInt16 = 15
        public static let digit1: UInt16 = 18, digit2: UInt16 = 19
        public static let returnKey: UInt16 = 36, tab: UInt16 = 48, space: UInt16 = 49
        public static let escape: UInt16 = 53, keypadEnter: UInt16 = 76
        public static let leftArrow: UInt16 = 123, rightArrow: UInt16 = 124, downArrow: UInt16 = 125, upArrow: UInt16 = 126
    }

    public let keyCode: UInt16
    public let modifiers: ShortcutModifiers

    public init(keyCode: UInt16, modifiers: ShortcutModifiers = []) {
        self.keyCode = Self.canonicalKeyCode(keyCode)
        self.modifiers = modifiers
    }

    public static func canonicalKeyCode(_ rawKeyCode: UInt16) -> UInt16 {
        rawKeyCode == KeyCode.keypadEnter ? KeyCode.returnKey : rawKeyCode
    }

    private static let keyLabels: [UInt16: String] = [
        KeyCode.keyD: "D", KeyCode.keyE: "E", KeyCode.keyF: "F", KeyCode.keyR: "R",
        KeyCode.digit1: "1", KeyCode.digit2: "2",
        KeyCode.returnKey: "↩", KeyCode.tab: "Tab", KeyCode.space: "Space", KeyCode.escape: "Esc",
        KeyCode.leftArrow: "←", KeyCode.rightArrow: "→", KeyCode.downArrow: "↓", KeyCode.upArrow: "↑",
    ]

    public var keyLabel: String { Self.keyLabels[keyCode] ?? "Key \(keyCode)" }
    public var displayText: String { modifiers.symbolPrefix + keyLabel }
    public var isSafeWhileTyping: Bool {
        modifiers.hasNonShiftModifier || keyCode == KeyCode.escape || keyCode == KeyCode.tab || keyCode == KeyCode.returnKey
    }
    public var commandCompanionBinding: ShortcutBinding {
        isSafeWhileTyping ? self : ShortcutBinding(keyCode: keyCode, modifiers: modifiers.union(.command))
    }
    public var optionCompanionBinding: ShortcutBinding {
        isSafeWhileTyping ? self : ShortcutBinding(keyCode: keyCode, modifiers: modifiers.union(.option))
    }
    public var shiftCompanionBinding: ShortcutBinding {
        ShortcutBinding(keyCode: keyCode, modifiers: modifiers.union(.shift))
    }

    public func matches(keyCode rawKeyCode: UInt16, modifiers eventModifiers: ShortcutModifiers) -> Bool {
        Self.canonicalKeyCode(rawKeyCode) == keyCode && eventModifiers == modifiers
    }

    public func matchesWithCommandCompanion(
        keyCode rawKeyCode: UInt16, modifiers eventModifiers: ShortcutModifiers, requireCommandForBareKey: Bool
    ) -> Bool {
        if isSafeWhileTyping { return matches(keyCode: rawKeyCode, modifiers: eventModifiers) }
        return (!requireCommandForBareKey && matches(keyCode: rawKeyCode, modifiers: eventModifiers))
            || commandCompanionBinding.matches(keyCode: rawKeyCode, modifiers: eventModifiers)
    }

    public func matchesWithOptionCompanion(
        keyCode rawKeyCode: UInt16, modifiers eventModifiers: ShortcutModifiers, requireOptionForBareKey: Bool
    ) -> Bool {
        if isSafeWhileTyping { return matches(keyCode: rawKeyCode, modifiers: eventModifiers) }
        return (!requireOptionForBareKey && matches(keyCode: rawKeyCode, modifiers: eventModifiers))
            || optionCompanionBinding.matches(keyCode: rawKeyCode, modifiers: eventModifiers)
    }
}

public enum WorkbenchShortcutAction: CaseIterable, Hashable, Sendable {
    case replayAudio, toggleAudioPlayPause, audioSkipBackward, audioSkipForward, holdToSpeak
    case confirmOrAdvance, revealAnswer, switchBlank, showHint, recallMissed, recallPassed
    case previousItem, nextItem, previousTurn, nextTurn, searchClips, lookupDictionary, editNote, cancelOrBack

    public var binding: ShortcutBinding {
        typealias K = ShortcutBinding.KeyCode
        switch self {
        case .replayAudio: return ShortcutBinding(keyCode: K.keyR)
        case .toggleAudioPlayPause, .holdToSpeak, .revealAnswer: return ShortcutBinding(keyCode: K.space)
        case .audioSkipBackward: return ShortcutBinding(keyCode: K.leftArrow, modifiers: .option)
        case .audioSkipForward: return ShortcutBinding(keyCode: K.rightArrow, modifiers: .option)
        case .confirmOrAdvance: return ShortcutBinding(keyCode: K.returnKey)
        case .switchBlank, .showHint: return ShortcutBinding(keyCode: K.tab)
        case .recallMissed: return ShortcutBinding(keyCode: K.digit1)
        case .recallPassed: return ShortcutBinding(keyCode: K.digit2)
        case .previousItem: return ShortcutBinding(keyCode: K.upArrow)
        case .nextItem: return ShortcutBinding(keyCode: K.downArrow)
        case .previousTurn: return ShortcutBinding(keyCode: K.leftArrow)
        case .nextTurn: return ShortcutBinding(keyCode: K.rightArrow)
        case .searchClips: return ShortcutBinding(keyCode: K.keyF, modifiers: .command)
        case .lookupDictionary: return ShortcutBinding(keyCode: K.keyD, modifiers: .command)
        case .editNote: return ShortcutBinding(keyCode: K.keyE, modifiers: .command)
        case .cancelOrBack: return ShortcutBinding(keyCode: K.escape)
        }
    }
}
