from __future__ import annotations

from pathlib import Path

from conftest import APP_SOURCES, VIEWS_DIR, compile_and_run_swift, extract_method_body
from test_design_system_lint import lint_swift_source, strip_swift_comments_and_strings

APP_DIR = APP_SOURCES / "App"
DATA_DIR = APP_SOURCES / "Data"
CLIPS_DIR = VIEWS_DIR / "Clips"
SETTINGS_DIR = VIEWS_DIR / "Settings"
SHARED_DIR = VIEWS_DIR / "Shared"
REVIEW_DIR = VIEWS_DIR / "Review"


class TestWorkbenchPreferencesRuntime:
    def test_shortcut_configuration_conflicts_swaps_persistence_and_appkit_matching(self, tmp_path: Path) -> None:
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
        // 1. Default configuration must have zero overlapping-scope conflicts.
        var cfg = WorkbenchShortcutConfiguration.default
        require(!cfg.hasCustomizations, "Default config must have no customizations")
        for action in WorkbenchShortcutAction.allCases {
            let def = cfg.binding(for: action)
            let conflicts = cfg.conflicts(for: def, assigningTo: action)
            require(conflicts.isEmpty, "Default conflict for \(action.rawValue): \(conflicts)")
        }

        // 2. Disjoint scopes can legally share Space / Tab without conflict.
        require(cfg.binding(for: .toggleAudioPlayPause).displayText == "Space", "Listening play/pause default")
        require(cfg.binding(for: .holdToSpeak).displayText == "Space", "Speaking holdToSpeak default")
        require(WorkbenchShortcutAction.holdToSpeak.title == "开始 / 停止录音", "Speaking holdToSpeak updated title")
        require(cfg.binding(for: .revealAnswer).displayText == "Space", "Clips revealAnswer default")
        require(cfg.binding(for: .switchBlank).displayText == "Tab", "Cloze switchBlank default")
        require(cfg.binding(for: .showHint).displayText == "Tab", "Clips showHint default")

        // 3. Overlapping scope conflicts and cross-companion conflict detection.
        let space = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.space)
        let replaySpaceConflicts = Set(cfg.conflicts(for: space, assigningTo: .replayAudio))
        require(
            replaySpaceConflicts == [.toggleAudioPlayPause, .holdToSpeak, .revealAnswer],
            "Expected replayAudio=Space to conflict with disjoint Space owners, got \(replaySpaceConflicts)"
        )

        // Assigning Cmd+R to searchClips must conflict with replayAudio(R)'s clipsBrowse companion (Cmd+R).
        let cmdR = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyR, modifiers: .command)
        let searchCmdRConflicts = cfg.conflicts(for: cmdR, assigningTo: .searchClips)
        require(searchCmdRConflicts == [.replayAudio], "Expected Cmd+R on searchClips to conflict with replayAudio")

        // 4. Resolving multi-scope conflict via swap preserves global zero-conflict invariant.
        require(cfg.assignResolvingConflicts(space, for: .replayAudio), "Multi-scope swap should succeed")
        require(cfg.binding(for: .replayAudio) == space, "replayAudio updated to Space")
        require(cfg.binding(for: .toggleAudioPlayPause).keyCode == ShortcutBinding.KeyCode.keyR, "playPause swapped to R")
        require(cfg.binding(for: .holdToSpeak).keyCode == ShortcutBinding.KeyCode.keyR, "holdToSpeak swapped to R")
        require(cfg.binding(for: .revealAnswer).keyCode == ShortcutBinding.KeyCode.keyR, "revealAnswer swapped to R")
        for action in WorkbenchShortcutAction.allCases {
            require(cfg.conflicts(for: cfg.binding(for: action), assigningTo: action).isEmpty, "Invariant broken for \(action)")
        }

        // 5. Resetting single action that would collide with another customized action resolves cleanly.
        cfg.reset(.replayAudio)
        require(cfg.binding(for: .replayAudio) == WorkbenchShortcutAction.replayAudio.defaultBinding, "replayAudio reset to R")
        for action in WorkbenchShortcutAction.allCases {
            require(cfg.conflicts(for: cfg.binding(for: action), assigningTo: action).isEmpty, "Post-reset invariant broken for \(action)")
        }
        cfg.resetAll()
        require(!cfg.hasCustomizations, "resetAll clears customizations")

        // 6. Reserved shortcuts, typing-safe enforcement, and safe command-companion fallback.
        require(ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyQ, modifiers: .command).isReservedSystemShortcut, "Cmd+Q reserved")
        require(ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyC, modifiers: .command).isReservedSystemShortcut, "Cmd+C reserved")
        require(ShortcutBinding(keyCode: ShortcutBinding.KeyCode.comma, modifiers: .command).isReservedSystemShortcut, "Cmd+, reserved")
        require(ShortcutBinding(keyCode: ShortcutBinding.KeyCode.digit1, modifiers: .command).isReservedSystemShortcut, "Cmd+1 reserved")
        let bareC = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyC)
        require(bareC.commandCompanionBinding == ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyC, modifiers: .option), "Bare C falls back to Opt+C")

        require(WorkbenchShortcutAction.switchBlank.requiresTypingSafeBinding, "switchBlank requires typing-safe binding")
        require(WorkbenchShortcutAction.cancelOrBack.requiresTypingSafeBinding, "cancelOrBack requires typing-safe binding")
        require(!WorkbenchShortcutAction.replayAudio.requiresTypingSafeBinding, "replayAudio allows bare keys")

        let bareN = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyN)
        let bareQ = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyQ)
        let bareDelete = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.delete)
        let shiftA = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyA, modifiers: .shift)
        let cmdPeriod = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.period, modifiers: .command)
        let cmdJ = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyJ, modifiers: .command)
        let optTab = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.tab, modifiers: .option)

        for unsafe in [bareN, bareQ, space, bareDelete, shiftA] {
            require(!WorkbenchShortcutAction.switchBlank.allowsBinding(unsafe), "switchBlank must reject \(unsafe.displayText)")
            require(!WorkbenchShortcutAction.cancelOrBack.allowsBinding(unsafe), "cancelOrBack must reject \(unsafe.displayText)")
        }
        require(WorkbenchShortcutAction.cancelOrBack.allowsBinding(cmdPeriod), "cancelOrBack allows Cmd+.")
        require(WorkbenchShortcutAction.switchBlank.allowsBinding(cmdJ), "switchBlank allows Cmd+J")
        require(WorkbenchShortcutAction.switchBlank.allowsBinding(optTab), "switchBlank allows Opt+Tab")

        // Sanitizer must drop unsafe persisted bindings on switchBlank / cancelOrBack back to defaults.
        let unsafeJSON = try! JSONEncoder().encode([
            WorkbenchShortcutAction.switchBlank.rawValue: bareN,
            WorkbenchShortcutAction.cancelOrBack.rawValue: bareQ,
        ])
        let sanitized = WorkbenchShortcutConfiguration.decodeJSONData(unsafeJSON)
        require(sanitized.binding(for: .switchBlank) == WorkbenchShortcutAction.switchBlank.defaultBinding, "Sanitizer drops unsafe switchBlank")
        require(sanitized.binding(for: .cancelOrBack) == WorkbenchShortcutAction.cancelOrBack.defaultBinding, "Sanitizer drops unsafe cancelOrBack")

        // Safe conflict-swap invariant: swapping bare-key replayAudio (R) into cancelOrBack's custom Cmd+. slot
        // must NEVER move bare R onto cancelOrBack; cancelOrBack must safely reset to Esc instead.
        var swapCfg = WorkbenchShortcutConfiguration.default
        swapCfg.setBinding(cmdPeriod, for: .cancelOrBack)
        require(swapCfg.binding(for: .cancelOrBack) == cmdPeriod, "cancelOrBack customized to Cmd+.")
        require(swapCfg.assignResolvingConflicts(cmdPeriod, for: .replayAudio), "Swapping replayAudio into Cmd+. succeeds safely")
        require(swapCfg.binding(for: .replayAudio) == cmdPeriod, "replayAudio assigned Cmd+.")
        require(swapCfg.binding(for: .cancelOrBack) == WorkbenchShortcutAction.cancelOrBack.defaultBinding, "cancelOrBack reset safely to Esc, not R")
        require(WorkbenchShortcutAction.cancelOrBack.allowsBinding(swapCfg.binding(for: .cancelOrBack)), "cancelOrBack remains typing-safe")

        // Same invariant for switchBlank (Cmd+J) when bare replayAudio (R) takes Cmd+J.
        var blankSwapCfg = WorkbenchShortcutConfiguration.default
        blankSwapCfg.setBinding(cmdJ, for: .switchBlank)
        require(blankSwapCfg.assignResolvingConflicts(cmdJ, for: .replayAudio), "Swapping replayAudio into switchBlank Cmd+J succeeds safely")
        require(blankSwapCfg.binding(for: .replayAudio) == cmdJ, "replayAudio assigned Cmd+J")
        require(blankSwapCfg.binding(for: .switchBlank) == WorkbenchShortcutAction.switchBlank.defaultBinding, "switchBlank reset safely to Tab, not R")
        require(WorkbenchShortcutAction.switchBlank.allowsBinding(blankSwapCfg.binding(for: .switchBlank)), "switchBlank remains typing-safe")

        // 7. JSON round-trip and malformed data resilience.
        let keyP = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyP)
        cfg.setBinding(keyP, for: .replayAudio)
        let encoded = cfg.encodeJSONData()
        require(encoded != nil, "JSON encode succeeds")
        let decoded = WorkbenchShortcutConfiguration.decodeJSONData(encoded!)
        require(decoded == cfg, "JSON round-trip equality")
        let fallback = WorkbenchShortcutConfiguration.decodeJSONData(Data("{bad json".utf8))
        require(fallback == .default, "Malformed JSON falls back to default")

        // 8. Isolated UserDefaults store migration, persistence & NSEvent matching.
        let suiteName = "ielts.workbench.test.prefs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fputs("Failed to create UserDefaults suite\n", stderr)
            exit(3)
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Pre-seed legacy accent key to confirm seamless migration.
        defaults.set(ClipSpeechAccent.american.rawValue, forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey)
        let store = WorkbenchPreferencesStore(userDefaults: defaults)
        require(store.speechAccent == .american, "Migrated legacy accent key")
        store.speechAccent = .australian
        require(defaults.string(forKey: WorkbenchPreferencesKeys.speechAccentDefaultsKey) == "en-AU", "Persisted accent change")

        // Store must reject bare unsafe keys for switchBlank / cancelOrBack and accept typing-safe ones.
        require(!store.setShortcut(bareN, for: .switchBlank), "store rejects bare N for switchBlank")
        require(!store.setShortcut(bareQ, for: .cancelOrBack), "store rejects bare Q for cancelOrBack")
        require(!store.setShortcut(bareDelete, for: .cancelOrBack), "store rejects Delete for cancelOrBack")
        require(store.setShortcut(cmdPeriod, for: .cancelOrBack), "store accepts Cmd+. for cancelOrBack")

        // Customize holdToSpeak -> V, replayAudio -> P, verify persistence across new store instance.
        let keyV = ShortcutBinding(keyCode: ShortcutBinding.KeyCode.keyV)
        require(store.setShortcut(keyV, for: .holdToSpeak), "Set holdToSpeak=V")
        require(store.setShortcut(keyP, for: .replayAudio), "Set replayAudio=P")

        let reloaded = WorkbenchPreferencesStore(userDefaults: defaults)
        require(reloaded.speechAccent == .australian, "Reloaded accent")
        require(reloaded.binding(for: .holdToSpeak) == keyV, "Reloaded holdToSpeak=V")
        require(reloaded.binding(for: .replayAudio) == keyP, "Reloaded replayAudio=P")
        require(reloaded.binding(for: .cancelOrBack) == cmdPeriod, "Reloaded cancelOrBack=Cmd+.")

        // Verify NSEvent matching for customized keys + text-input safety + BackTab + Return/KeypadEnter.
        let evBareP = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyP, chars: "p")
        let evCmdP = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyP, modifiers: .command, chars: "p")
        let evShiftCmdP = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyP, modifiers: [.command, .shift], chars: "P")
        require(reloaded.matchesReplayAudio(evBareP, isTextInputFocused: false), "Bare P replays when unfocused")
        require(!reloaded.matchesReplayAudio(evBareP, isTextInputFocused: true), "Bare P does NOT steal typing when focused")
        require(reloaded.matchesReplayAudio(evCmdP, isTextInputFocused: true), "Cmd+P replays while typing")
        require(!reloaded.matchesReplayAudio(evBareP, isTextInputFocused: false, requireCommandForBareKey: true), "Clips browse preserves type-to-search")
        require(reloaded.matchesReplayAudio(evCmdP, isTextInputFocused: false, requireCommandForBareKey: true), "Clips browse Cmd+P plays term")
        require(reloaded.matchesReplaySentence(evShiftCmdP), "Clips browse Shift+Cmd+P plays sentence")

        let evKeypadEnter = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keypadEnter, chars: "\r")
        require(reloaded.matchesConfirmOrAdvance(evKeypadEnter, isTextInputFocused: true), "Keypad enter matches Return")

        let evTab = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.tab, chars: "\t")
        let evShiftTab = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.tab, modifiers: .shift, chars: "\u{19}")
        let evDigit9 = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.digit9, chars: "9")
        require(reloaded.matchesBlankSwitch(evTab, isTextInputFocused: true) == (true, false), "Tab switches forward while typing")
        require(reloaded.matchesBlankSwitch(evShiftTab, isTextInputFocused: true) == (true, true), "Shift+Tab switches backward while typing")
        require(reloaded.matchesBlankSwitch(evDigit9, isTextInputFocused: true) == (false, false), "Digit 9 must NEVER be misread as BackTab")

        // Verify matchesCancel while text input is focused: Cmd+. and physical Esc work, bare Q does not.
        let evEsc = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.escape)
        let evCmdPeriod = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.period, modifiers: .command, chars: ".")
        let evBareQ = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyQ, chars: "q")
        require(reloaded.matchesCancel(evCmdPeriod, isTextInputFocused: true), "Custom Cmd+. cancels while typing")
        require(reloaded.matchesCancel(evEsc, isTextInputFocused: true), "Physical Esc always cancels while typing")
        require(!reloaded.matchesCancel(evBareQ, isTextInputFocused: true), "Bare Q never cancels while typing")

        // Verify captureBinding behavior (Esc cancels, Cmd+Q rejected, bare keys rejected for switchBlank/cancelOrBack).
        require(WorkbenchPreferencesStore.captureBinding(from: evEsc, for: .cancelOrBack) == .cancel, "Esc cancels capture")
        let evCmdQ = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyQ, modifiers: .command, chars: "q")
        if case .rejected = WorkbenchPreferencesStore.captureBinding(from: evCmdQ, for: .replayAudio) {
        } else {
            require(false, "Cmd+Q must be rejected")
        }
        let evBareN = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.keyN, chars: "n")
        let evSpace = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.space, chars: " ")
        let evDelete = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.delete, chars: "\u{7f}")
        for (ev, target, label) in [
            (evBareN, WorkbenchShortcutAction.switchBlank, "bare N for switchBlank"),
            (evSpace, WorkbenchShortcutAction.switchBlank, "Space for switchBlank"),
            (evBareQ, WorkbenchShortcutAction.cancelOrBack, "bare Q for cancelOrBack"),
            (evDelete, WorkbenchShortcutAction.cancelOrBack, "Delete for cancelOrBack"),
        ] {
            if case .rejected = WorkbenchPreferencesStore.captureBinding(from: ev, for: target) {
            } else {
                require(false, "Expected rejection for \(label)")
            }
        }
        require(
            WorkbenchPreferencesStore.captureBinding(from: evCmdPeriod, for: .cancelOrBack) == .captured(cmdPeriod),
            "Cmd+. captured cleanly for cancelOrBack"
        )
        let evOptLeft = makeKeyEvent(keyCode: ShortcutBinding.KeyCode.leftArrow, modifiers: .option)
        require(
            WorkbenchPreferencesStore.captureBinding(from: evOptLeft, for: .audioSkipBackward)
                == .captured(ShortcutBinding(keyCode: ShortcutBinding.KeyCode.leftArrow, modifiers: .option)),
            "Opt+Left captured cleanly"
        )

        // 9. Reicon setting2 exists and has non-empty SVG path.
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

    def test_settings_view_is_strictly_accent_and_shortcuts_only_and_lint_clean(self) -> None:
        settings_path = SETTINGS_DIR / "SettingsView.swift"
        assert settings_path.is_file(), "Missing SettingsView.swift"
        raw = settings_path.read_text(encoding="utf-8")
        assert lint_swift_source(raw, "app/Sources/Views/Settings/SettingsView.swift") == []

        assert 'Text("口音")' in raw
        assert 'Text("快捷键")' in raw
        assert "ClipSpeechAccent.allCases" in raw
        assert "ShortcutGroup.allCases" in raw
        assert "WindowKeyDownMonitor(" in raw
        assert "恢复默认" in raw
        assert "交换" in raw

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
                '"返回词句 Esc"',
                '"清除 Esc"',
                '"搜索 ⌘F"',
                '"查词 ⌘D"',
                '"重播 ⌘R"',
                '"重播 R"',
                '"提示 Tab"',
                '"提示 H"',
                '"揭晓 Space"',
                '"揭晓 ⌥Space"',
                '"没想起 1"',
                '"记住了 2"',
                '"下一题 Enter"',
                '"取消 Esc"',
                '"保存 ⌘↩"',
                '"朗读 R"',
            ):
                assert stale_tip not in src, f"Stale hardcoded shortcut tooltip {stale_tip} found in {label}"

    def test_review_and_verification_handlers_wired_to_preferences_store(self) -> None:
        verification_sprint = (REVIEW_DIR / "Verification" / "ReviewVerificationSprintView.swift").read_text(
            encoding="utf-8"
        )
        listening_view = (REVIEW_DIR / "ListeningReviewView.swift").read_text(encoding="utf-8")
        reading_view = (REVIEW_DIR / "ReadingReviewView.swift").read_text(encoding="utf-8")
        objective_questions_column = (REVIEW_DIR / "Components" / "ObjectiveReviewQuestionsColumn.swift").read_text(
            encoding="utf-8"
        )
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
        ), (
            "ReadingReviewView must consume WorkbenchPreferencesStore.shared directly or via ObjectiveReviewNavigation.nextQuestionForKeyEvent"
        )
        assert "static func nextQuestionForKeyEvent(" in objective_questions_column
        assert "prefs.matches(.nextItem, event: event)" in objective_questions_column
        assert "prefs.matches(.previousItem, event: event)" in objective_questions_column

        assert "event.keyCode == 25" not in strip_swift_comments_and_strings(verification_sprint)
        assert "ShortcutBinding" in (DATA_DIR / "WorkbenchPreferences.swift").read_text(encoding="utf-8")

        settings_raw = (SETTINGS_DIR / "SettingsView.swift").read_text(encoding="utf-8")
        assert "captureBinding(from: event, for: action)" in settings_raw
        for tok in (
            "recordingGuidanceBanner(",
            "键位规则说明",
            "DSInlineDisclosure(",
            "restoreShortcutConfiguration(",
            '"撤销"',
            '"重新录制"',
            "minWidth: 96",
            "accentTooltip",
            "recordOptimisticUpdate(",
            "recordErrorAndRecovery(",
            ".settingsChange",
        ):
            assert tok in settings_raw, f"SettingsView missing Stage 1/2 UX or observability token: {tok}"
        assert "matchesCancel(event, isTextInputFocused:" in verification_sprint
        assert "matchesBlankSwitch(event, isTextInputFocused:" in verification_sprint
        assert "matchesCancel(event, isTextInputFocused:" in (
            CLIPS_DIR / "ClipConsolidationSprintView.swift"
        ).read_text(encoding="utf-8")
        assert "matchesCancel(event, isTextInputFocused: true)" in (CLIPS_DIR / "ClipsNoteEditor.swift").read_text(
            encoding="utf-8"
        )
        assert "matchesCancel(event, isTextInputFocused:" in (CLIPS_DIR / "VocabClipsView.swift").read_text(
            encoding="utf-8"
        )
        assert "isTextInputFocused:" in (SHARED_DIR / "LocalDictionaryPopover.swift").read_text(encoding="utf-8")
