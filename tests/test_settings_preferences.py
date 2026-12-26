from __future__ import annotations

from pathlib import Path

import pytest

from conftest import APP_SOURCES, VIEWS_DIR, compile_and_run_swift, extract_method_body
from test_design_system_lint import lint_swift_source, strip_swift_comments_and_strings

APP_DIR = APP_SOURCES / "App"
DATA_DIR = APP_SOURCES / "Data"
CLIPS_DIR = VIEWS_DIR / "Clips"
SETTINGS_DIR = VIEWS_DIR / "Settings"
SHARED_DIR = VIEWS_DIR / "Shared"
REVIEW_DIR = VIEWS_DIR / "Review"

@pytest.mark.requires_macos
class TestWorkbenchPreferencesRuntime:
    def test_fixed_shortcuts_accent_persistence_and_appkit_matching(self, tmp_path: Path) -> None:
        swift_harness = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("ASSERT FAILED: \(message)\n", stderr)
        exit(1)
    }
}

func makeKeyEvent(
    type: NSEvent.EventType = .keyDown,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags = [],
    chars: String = ""
) -> NSEvent {
    guard let event = NSEvent.keyEvent(
        with: type,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: chars,
        charactersIgnoringModifiers: chars,
        isARepeat: false,
        keyCode: keyCode
    ) else {
        fputs("Failed to synthesize NSEvent for keyCode=\(keyCode)\n", stderr)
        exit(2)
    }
    return event
}

@main
struct PreferencesProbe {
    @MainActor
    static func main() {
        let suiteName = "ielts.workbench.test.prefs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fputs("Failed to create UserDefaults suite\n", stderr)
            exit(3)
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. The accent persists. Key overrides saved by builds that allowed rebinding are ignored.
        defaults.set(ClipSpeechAccent.american.rawValue, forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey)
        defaults.set(Data(#"{"replayAudio":{"keyCode":35,"modifiers":0}}"#.utf8), forKey: "ielts.workbench.shortcuts.v1")
        let store = WorkbenchPreferencesStore(userDefaults: defaults)
        require(store.speechAccent == .american, "Loaded the saved accent")
        store.speechAccent = .australian
        require(defaults.string(forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey) == "en-AU", "Persisted accent change")
        require(WorkbenchPreferencesStore(userDefaults: defaults).speechAccent == .australian, "Reloaded accent")

        // 2. Every shortcut has its fixed key.
        let expectedKeys: [WorkbenchShortcutAction: String] = [
            .replayAudio: "R", .toggleAudioPlayPause: "Space", .audioSkipBackward: "⌥←", .audioSkipForward: "⌥→",
            .holdToSpeak: "Space", .confirmOrAdvance: "↩", .revealAnswer: "Space", .switchBlank: "Tab", .showHint: "Tab",
            .recallMissed: "1", .recallPassed: "2", .previousItem: "↑", .nextItem: "↓", .previousTurn: "←", .nextTurn: "→",
            .searchClips: "⌘F", .lookupDictionary: "⌘D", .editNote: "⌘E", .cancelOrBack: "Esc",
        ]
        for action in WorkbenchShortcutAction.allCases {
            let shown = store.displayText(for: action)
            require(shown == expectedKeys[action], "\(action) is \(shown), expected \(expectedKeys[action] ?? "an entry in this table")")
        }

        // 3. Shortcuts that are live on the same screen never share a key.
        let screens: [(name: String, actions: [WorkbenchShortcutAction])] = [
            ("listening review", [
                .replayAudio, .toggleAudioPlayPause, .audioSkipBackward, .audioSkipForward, .previousItem, .nextItem, .cancelOrBack,
            ]),
            ("speaking review", [.toggleAudioPlayPause, .previousItem, .nextItem, .previousTurn, .nextTurn, .cancelOrBack]),
            ("cloze verification", [.replayAudio, .confirmOrAdvance, .switchBlank, .cancelOrBack]),
            ("spoken verification", [.replayAudio, .holdToSpeak, .confirmOrAdvance, .cancelOrBack]),
            ("clips browse", [.replayAudio, .previousItem, .nextItem, .searchClips, .lookupDictionary, .editNote, .cancelOrBack]),
            ("clips sprint", [
                .replayAudio, .confirmOrAdvance, .revealAnswer, .showHint, .recallMissed, .recallPassed,
                .lookupDictionary, .editNote, .cancelOrBack,
            ]),
        ]
        for screen in screens {
            let keys = Set(screen.actions.map { store.binding(for: $0) })
            require(keys.count == screen.actions.count, "Two shortcuts share a key in \(screen.name)")
        }

        // 4. Bare keys never steal typing; their modified companions still work there.
        let evR = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyR, chars: "r")
        let evCmdR = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyR, modifiers: .command, chars: "r")
        let evShiftCmdR = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyR, modifiers: [.command, .shift], chars: "R")
        require(store.matchesReplayAudio(evR, isTextInputFocused: false), "Bare R replays when unfocused")
        require(!store.matchesReplayAudio(evR, isTextInputFocused: true), "Bare R does NOT steal typing when focused")
        require(store.matchesReplayAudio(evCmdR, isTextInputFocused: true), "Cmd+R replays while typing")
        require(!store.matchesReplayAudio(evR, isTextInputFocused: false, requireCommandForBareKey: true), "Clips browse preserves type-to-search")
        require(store.matchesReplayAudio(evCmdR, isTextInputFocused: false, requireCommandForBareKey: true), "Clips browse Cmd+R plays term")
        require(store.matchesReplaySentence(evShiftCmdR), "Clips browse Shift+Cmd+R plays sentence")

        let evSpace = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.space, chars: " ")
        let evOptSpace = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.space, modifiers: .option, chars: " ")
        require(store.matchesRevealAnswer(evSpace, isTypingPrompt: false), "Space reveals a recall card")
        require(!store.matchesRevealAnswer(evSpace, isTypingPrompt: true), "Space stays a space while typing an answer")
        require(store.matchesRevealAnswer(evOptSpace, isTypingPrompt: true), "Opt+Space reveals while typing an answer")
        require(store.matchesSecondarySpaceAdvance(evSpace), "Space also advances after judging")
        require(!store.matchesSecondarySpaceAdvance(evOptSpace), "Only bare Space advances")

        let evKeypadEnter = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keypadEnter, chars: "\r")
        require(store.matchesConfirmOrAdvance(evKeypadEnter, isTextInputFocused: true), "Keypad enter matches Return")

        let evTab = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.tab, chars: "\t")
        let evShiftTab = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.tab, modifiers: .shift, chars: "\u{19}")
        let evDigit9 = makeKeyEvent(keyCode: 25, chars: "9")
        require(store.matchesBlankSwitch(evTab, isTextInputFocused: true) == (true, false), "Tab switches forward while typing")
        require(store.matchesBlankSwitch(evShiftTab, isTextInputFocused: true) == (true, true), "Shift+Tab switches backward while typing")
        require(store.matchesBlankSwitch(evDigit9, isTextInputFocused: true) == (false, false), "Digit 9 must NEVER be misread as BackTab")
        require(store.matchesShowHint(evTab, isTextInputFocused: true), "Tab shows a hint while typing")

        let evEsc = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.escape)
        let evBareQ = makeKeyEvent(keyCode: 12, chars: "q")
        require(store.matchesCancel(evEsc, isTextInputFocused: true), "Esc always cancels while typing")
        require(!store.matchesCancel(evBareQ, isTextInputFocused: true), "Bare Q never cancels while typing")

        // 5. Reicon setting2 exists and has non-empty SVG path.
        require(ReiconName.allCases.contains(.setting2), "ReiconName.setting2 registered")
        require(!ReiconName.setting2.rawValue.isEmpty, "ReiconName.setting2 path non-empty")

        print("OK")
    }
}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "workbench_preferences_probe",
            swift_harness,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        assert stdout.strip().splitlines()[-1] == "OK"

class TestSettingsAndShortcutContracts:
    def test_sidebar_bottom_settings_entry_and_app_commands(self) -> None:
        ctrl_raw = (APP_DIR / "WorkbenchController.swift").read_text(encoding="utf-8")
        main_raw = (APP_DIR / "MainWindowView.swift").read_text(encoding="utf-8")
        app_raw = (APP_DIR / "IELTSWorkbenchApp.swift").read_text(encoding="utf-8")

        tab_body = extract_method_body(ctrl_raw, r"public\s+enum\s+SidebarTab\b[^{]*\{")
        assert "case dashboard, practice, review, clips, settings" in tab_body
        assert "primaryTabs" in tab_body
        assert 'case .settings: "设置"' in tab_body
        assert "case .settings: .setting2" in tab_body

        sidebar_body = extract_method_body(main_raw, r"private\s+var\s+sidebarView\s*:\s*some\s+View\s*\{")
        primary_idx = sidebar_body.find("SidebarTab.primaryTabs")
        spacer_idx = sidebar_body.find("Spacer(minLength: 0)")
        settings_idx = sidebar_body.find("tab: .settings")
        assert -1 not in (primary_idx, spacer_idx, settings_idx)
        assert primary_idx < spacer_idx < settings_idx, "Settings entry must be pinned below Spacer at sidebar bottom"

        tabs_body = extract_method_body(main_raw, r"private\s+var\s+persistentTabsContainer\s*:\s*some\s+View\s*\{")
        assert "SettingsView(isActive: active == .settings)" in tabs_body

        assert "CommandGroup(replacing: .appSettings)" in app_raw
        assert '.keyboardShortcut(",", modifiers: .command)' in app_raw
        assert "SidebarTab.primaryTabs" in app_raw

    def test_settings_view_is_strictly_accent_only_and_lint_clean(self) -> None:
        settings_path = SETTINGS_DIR / "SettingsView.swift"
        assert settings_path.is_file(), "Missing SettingsView.swift"
        raw = settings_path.read_text(encoding="utf-8")
        assert lint_swift_source(raw, "app/Sources/Views/Settings/SettingsView.swift") == []

        assert 'Text("口音")' in raw
        for tok in ("ClipSpeechAccent.allCases", "accentTooltip", "recordOptimisticUpdate(", ".settingsChange"):
            assert tok in raw, f"SettingsView missing accent UX or observability token: {tok}"

        for removed in ("快捷键", "ShortcutGroup", "WorkbenchShortcutAction", "captureBinding(", "WindowKeyDownMonitor("):
            assert removed not in raw, f"SettingsView must not expose shortcut customization: {removed!r}"

        for forbidden in ("目标分", "诊断", "数据库", "DatabaseManager", "TargetConfig", "agy -p", "openai.com"):
            assert forbidden not in raw, f"SettingsView must not contain unrelated setting {forbidden!r}"

    def test_inline_accent_menus_removed_and_unified_store_wired(self) -> None:
        menu_builders = (CLIPS_DIR / "ClipsMenuBuilders.swift").read_text(encoding="utf-8")
        vocab_clips = (CLIPS_DIR / "VocabClipsView.swift").read_text(encoding="utf-8")
        clips_sprint = (CLIPS_DIR / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        clips_detail = (CLIPS_DIR / "ClipDetailPaneView.swift").read_text(encoding="utf-8")
        clips_lexicon = (CLIPS_DIR / "ClipLexiconServices.swift").read_text(encoding="utf-8")
        dict_popover = (SHARED_DIR / "LocalDictionaryPopover.swift").read_text(encoding="utf-8")

        for forbidden in ("accentMenuGroup", "accentOptionItems", 'title: "口音"'):
            assert forbidden not in menu_builders
        assert "clips-sprint-accent-menu" not in clips_sprint
        assert "朗读口音" not in clips_sprint
        assert "WorkbenchPreferencesStore" in clips_lexicon
        assert "WorkbenchPreferencesStore.shared.speechAccent" in dict_popover
        assert "ielts.workbench.clips.speechAccent" not in dict_popover
        assert "ielts.workbench.clips.speechAccent" not in clips_lexicon

        for label, src in (
            ("VocabClipsView", vocab_clips),
            ("ClipConsolidationSprintView", clips_sprint),
            ("ClipDetailPaneView", clips_detail),
        ):
            for stale_tip in (
                '"返回词句 Esc"', '"清除 Esc"', '"搜索 ⌘F"', '"查词 ⌘D"',
                '"重播 ⌘R"', '"重播 R"', '"提示 Tab"', '"提示 H"',
                '"揭晓 Space"', '"揭晓 ⌥Space"', '"没想起 1"', '"记住了 2"', '"下一题 Enter"',
                '"取消 Esc"', '"保存 ⌘↩"', '"朗读 R"',
            ):
                assert stale_tip not in src, f"Stale hardcoded shortcut tooltip {stale_tip} found in {label}"

    def test_review_and_verification_handlers_wired_to_preferences_store(self) -> None:
        verification_sprint = (REVIEW_DIR / "Verification" / "ReviewVerificationSprintView.swift").read_text(encoding="utf-8")
        listening_view = (REVIEW_DIR / "ListeningReviewView.swift").read_text(encoding="utf-8")
        reading_view = (REVIEW_DIR / "ReadingReviewView.swift").read_text(encoding="utf-8")
        objective_questions_column = (REVIEW_DIR / "Components" / "ObjectiveReviewQuestionsColumn.swift").read_text(encoding="utf-8")
        speaking_view = (REVIEW_DIR / "SpeakingReviewView.swift").read_text(encoding="utf-8")
        writing_view = (REVIEW_DIR / "WritingReviewView.swift").read_text(encoding="utf-8")
        review_helpers = (REVIEW_DIR / "ReviewHelpers.swift").read_text(encoding="utf-8")

        assert '"返回复盘 Esc"' not in verification_sprint
        assert "heldSpeakKeyCode" in verification_sprint
        assert "event.keyCode == 49" not in strip_swift_comments_and_strings(verification_sprint)

        for name, src in (
            ("ReviewVerificationSprintView", verification_sprint),
            ("ListeningReviewView", listening_view),
            ("ObjectiveReviewQuestionsColumn", objective_questions_column),
            ("SpeakingReviewView", speaking_view),
            ("WritingReviewView", writing_view),
            ("ReviewHelpers", review_helpers),
        ):
            assert "WorkbenchPreferencesStore.shared" in src, f"{name} must consume WorkbenchPreferencesStore.shared"

        assert (
            "WorkbenchPreferencesStore.shared" in reading_view
            or "ObjectiveReviewNavigation.nextQuestionForKeyEvent(" in reading_view
        ), "ReadingReviewView must consume WorkbenchPreferencesStore.shared directly or via ObjectiveReviewNavigation.nextQuestionForKeyEvent"
        assert "static func nextQuestionForKeyEvent(" in objective_questions_column
        assert "prefs.matches(.nextItem, event: event)" in objective_questions_column
        assert "prefs.matches(.previousItem, event: event)" in objective_questions_column

        assert "event.keyCode == 25" not in strip_swift_comments_and_strings(verification_sprint)
        assert "ShortcutBinding" in (DATA_DIR / "WorkbenchPreferences.swift").read_text(encoding="utf-8")

        assert "matchesCancel(event, isTextInputFocused:" in verification_sprint
        assert "matchesBlankSwitch(event, isTextInputFocused:" in verification_sprint
        assert "matchesCancel(event, isTextInputFocused:" in (CLIPS_DIR / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        assert "matchesCancel(event, isTextInputFocused: true)" in (CLIPS_DIR / "ClipsNoteEditor.swift").read_text(encoding="utf-8")
        assert "matchesCancel(event, isTextInputFocused:" in (CLIPS_DIR / "VocabClipsView.swift").read_text(encoding="utf-8")
        assert "isTextInputFocused:" in (SHARED_DIR / "LocalDictionaryPopover.swift").read_text(encoding="utf-8")
