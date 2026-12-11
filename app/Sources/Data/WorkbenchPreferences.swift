import Foundation

public enum WorkbenchPreferencesKeys {
    public static let speechAccentDefaultsKey = "ielts.workbench.clips.speechAccent"
    public static let shortcutsDefaultsKey = "ielts.workbench.shortcuts.v1"
}

public struct ShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue & 0x0F
    }

    public static let control = ShortcutModifiers(rawValue: 1 << 0)
    public static let option = ShortcutModifiers(rawValue: 1 << 1)
    public static let shift = ShortcutModifiers(rawValue: 1 << 2)
    public static let command = ShortcutModifiers(rawValue: 1 << 3)

    public var hasNonShiftModifier: Bool {
        !intersection([.command, .option, .control]).isEmpty
    }

    public var symbolPrefix: String {
        var out = ""
        if contains(.control) { out.append("⌃") }
        if contains(.option) { out.append("⌥") }
        if contains(.shift) { out.append("⇧") }
        if contains(.command) { out.append("⌘") }
        return out
    }
}

public struct ShortcutBinding: Codable, Hashable, Sendable {
    public enum KeyCode {
        public static let keyA: UInt16 = 0
        public static let keyS: UInt16 = 1
        public static let keyD: UInt16 = 2
        public static let keyF: UInt16 = 3
        public static let keyH: UInt16 = 4
        public static let keyG: UInt16 = 5
        public static let keyZ: UInt16 = 6
        public static let keyX: UInt16 = 7
        public static let keyC: UInt16 = 8
        public static let keyV: UInt16 = 9
        public static let keyB: UInt16 = 11
        public static let keyQ: UInt16 = 12
        public static let keyW: UInt16 = 13
        public static let keyE: UInt16 = 14
        public static let keyR: UInt16 = 15
        public static let keyY: UInt16 = 16
        public static let keyT: UInt16 = 17
        public static let digit1: UInt16 = 18
        public static let digit2: UInt16 = 19
        public static let digit3: UInt16 = 20
        public static let digit4: UInt16 = 21
        public static let digit6: UInt16 = 22
        public static let digit5: UInt16 = 23
        public static let equal: UInt16 = 24
        public static let digit9: UInt16 = 25
        public static let digit7: UInt16 = 26
        public static let minus: UInt16 = 27
        public static let digit8: UInt16 = 28
        public static let digit0: UInt16 = 29
        public static let rightBracket: UInt16 = 30
        public static let keyO: UInt16 = 31
        public static let keyU: UInt16 = 32
        public static let leftBracket: UInt16 = 33
        public static let keyI: UInt16 = 34
        public static let keyP: UInt16 = 35
        public static let returnKey: UInt16 = 36
        public static let keyL: UInt16 = 37
        public static let keyJ: UInt16 = 38
        public static let quote: UInt16 = 39
        public static let keyK: UInt16 = 40
        public static let semicolon: UInt16 = 41
        public static let backslash: UInt16 = 42
        public static let comma: UInt16 = 43
        public static let slash: UInt16 = 44
        public static let keyN: UInt16 = 45
        public static let keyM: UInt16 = 46
        public static let period: UInt16 = 47
        public static let tab: UInt16 = 48
        public static let space: UInt16 = 49
        public static let grave: UInt16 = 50
        public static let delete: UInt16 = 51
        public static let escape: UInt16 = 53
        public static let keypadEnter: UInt16 = 76
        public static let leftArrow: UInt16 = 123
        public static let rightArrow: UInt16 = 124
        public static let downArrow: UInt16 = 125
        public static let upArrow: UInt16 = 126

        public static let modifierOnlyKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        public static let functionKeyCodes: Set<UInt16> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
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

    public static let keyLabels: [UInt16: String] = [
        KeyCode.keyA: "A", KeyCode.keyS: "S", KeyCode.keyD: "D", KeyCode.keyF: "F", KeyCode.keyH: "H",
        KeyCode.keyG: "G", KeyCode.keyZ: "Z", KeyCode.keyX: "X", KeyCode.keyC: "C", KeyCode.keyV: "V",
        KeyCode.keyB: "B", KeyCode.keyQ: "Q", KeyCode.keyW: "W", KeyCode.keyE: "E", KeyCode.keyR: "R",
        KeyCode.keyY: "Y", KeyCode.keyT: "T",
        KeyCode.digit1: "1", KeyCode.digit2: "2", KeyCode.digit3: "3", KeyCode.digit4: "4", KeyCode.digit5: "5",
        KeyCode.digit6: "6", KeyCode.digit7: "7", KeyCode.digit8: "8", KeyCode.digit9: "9", KeyCode.digit0: "0",
        KeyCode.equal: "=", KeyCode.minus: "-", KeyCode.rightBracket: "]", KeyCode.leftBracket: "[",
        KeyCode.keyO: "O", KeyCode.keyU: "U", KeyCode.keyI: "I", KeyCode.keyP: "P",
        KeyCode.returnKey: "↩", KeyCode.keyL: "L", KeyCode.keyJ: "J", KeyCode.quote: "'",
        KeyCode.keyK: "K", KeyCode.semicolon: ";", KeyCode.backslash: "\\", KeyCode.comma: ",",
        KeyCode.slash: "/", KeyCode.keyN: "N", KeyCode.keyM: "M", KeyCode.period: ".",
        KeyCode.tab: "Tab", KeyCode.space: "Space", KeyCode.grave: "`", KeyCode.delete: "⌫",
        KeyCode.escape: "Esc",
        82: "Num 0", 83: "Num 1", 84: "Num 2", 85: "Num 3", 86: "Num 4",
        87: "Num 5", 88: "Num 6", 89: "Num 7", 91: "Num 8", 92: "Num 9",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 109: "F10", 111: "F12", 118: "F4", 120: "F2", 122: "F1",
        115: "Home", 116: "PgUp", 117: "⌦", 119: "End", 121: "PgDn",
        KeyCode.leftArrow: "←", KeyCode.rightArrow: "→", KeyCode.downArrow: "↓", KeyCode.upArrow: "↑",
    ]

    public static func isSupportedKeyCode(_ rawKeyCode: UInt16) -> Bool {
        let code = canonicalKeyCode(rawKeyCode)
        return !KeyCode.modifierOnlyKeyCodes.contains(code) && keyLabels[code] != nil
    }

    public var keyLabel: String {
        Self.keyLabels[keyCode] ?? "Key \(keyCode)"
    }

    public var displayText: String {
        modifiers.symbolPrefix + keyLabel
    }

    public var isSafeWhileTyping: Bool {
        if modifiers.hasNonShiftModifier { return true }
        return keyCode == KeyCode.escape
            || keyCode == KeyCode.tab
            || keyCode == KeyCode.returnKey
            || KeyCode.functionKeyCodes.contains(keyCode)
    }

    public var isReservedSystemShortcut: Bool {
        guard modifiers == .command else { return false }
        let reservedKeys: Set<UInt16> = [
            KeyCode.keyQ, KeyCode.keyW, KeyCode.keyH, KeyCode.keyM, KeyCode.comma,
            KeyCode.digit1, KeyCode.digit2, KeyCode.digit3, KeyCode.digit4,
            KeyCode.keyC, KeyCode.keyV, KeyCode.keyX, KeyCode.keyA, KeyCode.keyZ,
        ]
        return reservedKeys.contains(keyCode)
    }

    public var commandCompanionBinding: ShortcutBinding {
        guard !isSafeWhileTyping else { return self }
        let candidate = ShortcutBinding(keyCode: keyCode, modifiers: modifiers.union(.command))
        return candidate.isReservedSystemShortcut ? optionCompanionBinding : candidate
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

    public func matchesKeyUp(keyCode rawKeyCode: UInt16) -> Bool {
        Self.canonicalKeyCode(rawKeyCode) == keyCode
    }

    public func matchesWithCommandCompanion(
        keyCode rawKeyCode: UInt16,
        modifiers eventModifiers: ShortcutModifiers,
        requireCommandForBareKey: Bool
    ) -> Bool {
        if isSafeWhileTyping {
            return matches(keyCode: rawKeyCode, modifiers: eventModifiers)
        }
        if !requireCommandForBareKey && matches(keyCode: rawKeyCode, modifiers: eventModifiers) {
            return true
        }
        return commandCompanionBinding.matches(keyCode: rawKeyCode, modifiers: eventModifiers)
    }

    public func matchesWithOptionCompanion(
        keyCode rawKeyCode: UInt16,
        modifiers eventModifiers: ShortcutModifiers,
        requireOptionForBareKey: Bool
    ) -> Bool {
        if isSafeWhileTyping {
            return matches(keyCode: rawKeyCode, modifiers: eventModifiers)
        }
        if !requireOptionForBareKey && matches(keyCode: rawKeyCode, modifiers: eventModifiers) {
            return true
        }
        return optionCompanionBinding.matches(keyCode: rawKeyCode, modifiers: eventModifiers)
    }
}

public enum ShortcutScope: String, CaseIterable, Hashable, Sendable {
    case reviewListening
    case reviewReading
    case reviewWriting
    case reviewSpeaking
    case verificationCloze
    case verificationSpoken
    case clipsBrowse
    case clipsSprint
}

public enum ShortcutGroup: String, CaseIterable, Identifiable, Hashable, Sendable {
    case audioAndSpeech
    case drillsAndConsolidation
    case navigationAndGeneral

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .audioAndSpeech: "音频与语音"
        case .drillsAndConsolidation: "答题与巩固"
        case .navigationAndGeneral: "浏览与通用"
        }
    }

    public var actions: [WorkbenchShortcutAction] {
        WorkbenchShortcutAction.allCases.filter { $0.group == self }
    }
}

public enum WorkbenchShortcutAction: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case replayAudio
    case toggleAudioPlayPause
    case audioSkipBackward
    case audioSkipForward
    case holdToSpeak

    case confirmOrAdvance
    case revealAnswer
    case switchBlank
    case showHint
    case recallMissed
    case recallPassed

    case previousItem
    case nextItem
    case previousTurn
    case nextTurn
    case searchClips
    case lookupDictionary
    case editNote
    case cancelOrBack

    public var id: String { rawValue }

    public var group: ShortcutGroup {
        switch self {
        case .replayAudio, .toggleAudioPlayPause, .audioSkipBackward, .audioSkipForward, .holdToSpeak:
            return .audioAndSpeech
        case .confirmOrAdvance, .revealAnswer, .switchBlank, .showHint, .recallMissed, .recallPassed:
            return .drillsAndConsolidation
        case .previousItem, .nextItem, .previousTurn, .nextTurn, .searchClips, .lookupDictionary, .editNote, .cancelOrBack:
            return .navigationAndGeneral
        }
    }

    public var title: String {
        switch self {
        case .replayAudio: "重播音频 / 朗读"
        case .toggleAudioPlayPause: "播放 / 暂停"
        case .audioSkipBackward: "快退 5 秒"
        case .audioSkipForward: "快进 5 秒"
        case .holdToSpeak: "开始 / 停止录音"
        case .confirmOrAdvance: "提交 / 下一题"
        case .revealAnswer: "揭晓答案"
        case .switchBlank: "切换填空"
        case .showHint: "逐步提示"
        case .recallMissed: "自评：没想起"
        case .recallPassed: "自评：记住了"
        case .previousItem: "上一项"
        case .nextItem: "下一项"
        case .previousTurn: "上一问"
        case .nextTurn: "下一问"
        case .searchClips: "搜索词句"
        case .lookupDictionary: "快速查词"
        case .editNote: "编辑备注"
        case .cancelOrBack: "返回 / 取消"
        }
    }

    public var scopeSummary: String {
        switch self {
        case .replayAudio: "复盘 · 验收 · 词句"
        case .toggleAudioPlayPause, .audioSkipBackward, .audioSkipForward: "听力复盘"
        case .holdToSpeak: "口语验收"
        case .confirmOrAdvance: "验收 · 词句巩固"
        case .revealAnswer, .showHint, .recallMissed, .recallPassed: "词句巩固"
        case .switchBlank: "多空验收"
        case .previousItem, .nextItem: "复盘 · 词句"
        case .previousTurn, .nextTurn: "口语复盘"
        case .searchClips, .lookupDictionary, .editNote: "词句"
        case .cancelOrBack: "全局"
        }
    }

    public var scopes: Set<ShortcutScope> {
        switch self {
        case .replayAudio:
            return [.reviewListening, .verificationCloze, .verificationSpoken, .clipsBrowse, .clipsSprint]
        case .toggleAudioPlayPause, .audioSkipBackward, .audioSkipForward:
            return [.reviewListening]
        case .holdToSpeak:
            return [.verificationSpoken]
        case .confirmOrAdvance:
            return [.verificationCloze, .verificationSpoken, .clipsSprint]
        case .revealAnswer, .showHint, .recallMissed, .recallPassed:
            return [.clipsSprint]
        case .switchBlank:
            return [.verificationCloze]
        case .previousItem, .nextItem:
            return [.reviewListening, .reviewReading, .reviewWriting, .reviewSpeaking, .clipsBrowse]
        case .previousTurn, .nextTurn:
            return [.reviewSpeaking]
        case .searchClips, .lookupDictionary, .editNote:
            return [.clipsBrowse]
        case .cancelOrBack:
            return Set(ShortcutScope.allCases)
        }
    }

    public var requiresTypingSafeBinding: Bool {
        switch self {
        case .switchBlank, .cancelOrBack:
            return true
        default:
            return false
        }
    }

    public func allowsBinding(_ binding: ShortcutBinding) -> Bool {
        guard ShortcutBinding.isSupportedKeyCode(binding.keyCode),
              !binding.isReservedSystemShortcut
        else { return false }
        if requiresTypingSafeBinding && !binding.isSafeWhileTyping {
            return false
        }
        return true
    }

    public var defaultBinding: ShortcutBinding {
        switch self {
        case .replayAudio: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyR)
        case .toggleAudioPlayPause: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space)
        case .audioSkipBackward: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.leftArrow, modifiers: .option)
        case .audioSkipForward: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.rightArrow, modifiers: .option)
        case .holdToSpeak: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space)
        case .confirmOrAdvance: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.returnKey)
        case .revealAnswer: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space)
        case .switchBlank: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.tab)
        case .showHint: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.tab)
        case .recallMissed: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.digit1)
        case .recallPassed: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.digit2)
        case .previousItem: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.upArrow)
        case .nextItem: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.downArrow)
        case .previousTurn: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.leftArrow)
        case .nextTurn: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.rightArrow)
        case .searchClips: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyF, modifiers: .command)
        case .lookupDictionary: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyD, modifiers: .command)
        case .editNote: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyE, modifiers: .command)
        case .cancelOrBack: return ShortcutBinding(keyCode: ShortcutBinding.KeyCode.escape)
        }
    }

    public func effectiveBindings(for binding: ShortcutBinding, in scope: ShortcutScope) -> Set<ShortcutBinding> {
        switch self {
        case .replayAudio:
            if scope == .clipsBrowse {
                let termBinding = binding.commandCompanionBinding
                return [termBinding, termBinding.shiftCompanionBinding]
            }
            if !binding.isSafeWhileTyping {
                return [binding, binding.commandCompanionBinding]
            }
            return [binding]
        case .revealAnswer, .showHint:
            if scope == .clipsSprint && !binding.isSafeWhileTyping {
                return [binding, binding.optionCompanionBinding]
            }
            return [binding]
        case .switchBlank:
            return [binding, binding.shiftCompanionBinding]
        default:
            return [binding]
        }
    }
}

public struct WorkbenchShortcutConfiguration: Codable, Equatable, Sendable {
    public private(set) var overrides: [String: ShortcutBinding]

    public init(overrides: [String: ShortcutBinding] = [:]) {
        var sanitized: [String: ShortcutBinding] = [:]
        for action in WorkbenchShortcutAction.allCases {
            guard let custom = overrides[action.rawValue],
                  action.allowsBinding(custom),
                  custom != action.defaultBinding
            else { continue }
            sanitized[action.rawValue] = custom
        }
        self.overrides = sanitized
    }

    public static let `default` = WorkbenchShortcutConfiguration()

    public var hasCustomizations: Bool { !overrides.isEmpty }

    public func binding(for action: WorkbenchShortcutAction) -> ShortcutBinding {
        overrides[action.rawValue] ?? action.defaultBinding
    }

    public func isCustomized(_ action: WorkbenchShortcutAction) -> Bool {
        overrides[action.rawValue] != nil
    }

    public func conflicts(
        for candidate: ShortcutBinding,
        assigningTo target: WorkbenchShortcutAction,
        ignoring ignoredActions: Set<WorkbenchShortcutAction> = []
    ) -> [WorkbenchShortcutAction] {
        var result: [WorkbenchShortcutAction] = []
        for other in WorkbenchShortcutAction.allCases {
            guard other != target, !ignoredActions.contains(other) else { continue }
            let sharedScopes = target.scopes.intersection(other.scopes)
            guard !sharedScopes.isEmpty else { continue }
            let otherBinding = binding(for: other)
            let hasOverlap = sharedScopes.contains { scope in
                let targetSet = target.effectiveBindings(for: candidate, in: scope)
                let otherSet = other.effectiveBindings(for: otherBinding, in: scope)
                return !targetSet.isDisjoint(with: otherSet)
            }
            if hasOverlap {
                result.append(other)
            }
        }
        return result
    }

    public mutating func setBinding(_ binding: ShortcutBinding, for action: WorkbenchShortcutAction) {
        guard action.allowsBinding(binding) else { return }
        if binding == action.defaultBinding {
            overrides.removeValue(forKey: action.rawValue)
        } else {
            overrides[action.rawValue] = binding
        }
    }

    public mutating func assignResolvingConflicts(
        _ newBinding: ShortcutBinding,
        for action: WorkbenchShortcutAction
    ) -> Bool {
        guard action.allowsBinding(newBinding) else {
            return false
        }
        let previousBinding = binding(for: action)
        let conflicting = conflicts(for: newBinding, assigningTo: action)
        var draft = self
        draft.setBinding(newBinding, for: action)
        if conflicting.isEmpty {
            self = draft
            return true
        }

        let remainingConflictSet = Set(conflicting)
        for item in conflicting {
            let ignored = remainingConflictSet.subtracting([item])
            if item.allowsBinding(previousBinding),
               draft.conflicts(for: previousBinding, assigningTo: item, ignoring: ignored).isEmpty
            {
                draft.setBinding(previousBinding, for: item)
            } else if item.allowsBinding(item.defaultBinding),
                      draft.conflicts(for: item.defaultBinding, assigningTo: item, ignoring: ignored).isEmpty
            {
                draft.setBinding(item.defaultBinding, for: item)
            } else {
                return false
            }
        }
        // Final global invariant verification: every touched action keeps a valid, non-conflicting binding.
        for touched in [action] + conflicting {
            let resolved = draft.binding(for: touched)
            guard touched.allowsBinding(resolved),
                  draft.conflicts(for: resolved, assigningTo: touched).isEmpty
            else {
                return false
            }
        }
        self = draft
        return true
    }

    public mutating func reset(_ action: WorkbenchShortcutAction) {
        let fallback = action.defaultBinding
        let conflicting = conflicts(for: fallback, assigningTo: action)
        if conflicting.isEmpty {
            overrides.removeValue(forKey: action.rawValue)
        } else {
            _ = assignResolvingConflicts(fallback, for: action)
        }
    }

    public mutating func resetAll() {
        overrides.removeAll()
    }

    public func encodeJSONData() -> Data? {
        try? JSONEncoder().encode(overrides)
    }

    public static func decodeJSONData(_ data: Data) -> WorkbenchShortcutConfiguration {
        guard let decoded = try? JSONDecoder().decode([String: ShortcutBinding].self, from: data) else {
            return .default
        }
        return WorkbenchShortcutConfiguration(overrides: decoded)
    }
}
