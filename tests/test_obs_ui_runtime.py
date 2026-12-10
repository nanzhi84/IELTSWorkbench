"""Stage 1 UI Events, Listening Audio Play Spans & Runtime Perf Observability test suite.

Verifies static architecture invariants, zero-overhead/zero-invalidation guarantees,
all 11 owned `obs_ui_events` hooks, Listening audio play span lifecycle & teardown ordering,
launch timing markers, bounded <=500ms termination flush, MetricKit subscriber,
event-driven `RuntimePerfSampler` checkpoints, and design-system / sync-DB-mutation compliance.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from test_design_system_lint import lint_swift_source, strip_swift_comments_and_strings
from test_performance_stability import _extract_brace_block, find_sync_main_thread_db_mutations

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app" / "Sources" / "App"
VIEWS_DIR = REPO_ROOT / "app" / "Sources" / "Views"

OWNED_SWIFT_FILES: tuple[Path, ...] = (
    APP_DIR / "IELTSWorkbenchApp.swift",
    APP_DIR / "MainWindowView.swift",
    APP_DIR / "WorkbenchController.swift",
    VIEWS_DIR / "Review" / "ReviewView.swift",
    VIEWS_DIR / "Review" / "ListeningReviewView.swift",
    VIEWS_DIR / "Review" / "ReadingReviewView.swift",
    VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift",
    VIEWS_DIR / "Clips" / "VocabClipsView.swift",
    VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift",
    VIEWS_DIR / "Dashboard" / "DashboardView.swift",
    VIEWS_DIR / "Shared" / "LocalDictionaryPopover.swift",
)


def _read(path: Path) -> tuple[str, str]:
    raw = path.read_text(encoding="utf-8")
    return raw, strip_swift_comments_and_strings(raw)


def _extract_method_body(code: str, func_pattern: str) -> str:
    match = re.search(func_pattern, code, re.DOTALL)
    assert match is not None, f"Could not find method matching {func_pattern!r}"
    brace_idx = code.find("{", match.end() - 1)
    assert brace_idx != -1, f"Could not find opening brace for {func_pattern!r}"
    return _extract_brace_block(code, brace_idx)


def _extract_class_body(code: str, class_name: str) -> str:
    match = re.search(rf"\bclass\s+{re.escape(class_name)}\b[^{{]*\{{", code)
    assert match is not None, f"Could not find class {class_name}"
    return _extract_brace_block(code, match.end() - 1)


# ---------------------------------------------------------------------------
# 1. Architecture, Zero-Overhead & Redline Invariants
# ---------------------------------------------------------------------------


class TestObservabilityArchitectureInvariants:
    def test_recorder_never_published_or_observed_object(self) -> None:
        for path in OWNED_SWIFT_FILES:
            _, code = _read(path)
            rel = path.relative_to(REPO_ROOT)
            assert not re.search(
                r"@Published[^\n]*\bobservabilityRecorder\b", code
            ), f"{rel} must NEVER mark observabilityRecorder as @Published"
            assert not re.search(
                r"@ObservedObject[^\n]*\bobservabilityRecorder\b", code
            ), f"{rel} must NEVER mark observabilityRecorder as @ObservedObject"
            assert not re.search(
                r"@StateObject[^\n]*\bObservabilityRecorder\b", code
            ), f"{rel} must NEVER wrap ObservabilityRecorder in @StateObject"

        _, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        assert re.search(
            r"public\s+private\(set\)\s+var\s+observabilityRecorder\s*:\s*ObservabilityRecorder\?",
            ctrl_code,
        ), "WorkbenchController must expose plain non-@Published `public private(set) var observabilityRecorder: ObservabilityRecorder?`"

    def test_transient_tracking_boxes_are_non_observed_reference_types(self) -> None:
        _, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        dwell_header = re.search(r"\bclass\s+ReviewDwellTracker\b([^{]*)\{", review_code)
        assert dwell_header is not None, "ReviewView must define ReviewDwellTracker"
        assert "ObservableObject" not in dwell_header.group(1), (
            "ReviewDwellTracker must NOT conform to ObservableObject"
        )
        dwell_body = _extract_class_body(review_code, "ReviewDwellTracker")
        assert "@Published" not in dwell_body, "ReviewDwellTracker must have zero @Published fields"

        _, reading_code = _read(VIEWS_DIR / "Review" / "ReadingReviewView.swift")
        part_header = re.search(r"\bclass\s+ReadingPartTrackingBox\b([^{]*)\{", reading_code)
        assert part_header is not None, "ReadingReviewView must define ReadingPartTrackingBox"
        assert "ObservableObject" not in part_header.group(1), (
            "ReadingPartTrackingBox must NOT conform to ObservableObject"
        )
        part_body = _extract_class_body(reading_code, "ReadingPartTrackingBox")
        assert "@Published" not in part_body, "ReadingPartTrackingBox must have zero @Published fields"

    def test_capture_batch_mode_gates_all_telemetry_and_raw_prune(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")

        cfg_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+configureObservabilityIfNeeded\b[^{]*\{"
        )
        guard_match = re.search(r"guard\s+!isCaptureBatchMode\s+else\s*\{", cfg_body)
        assert guard_match is not None, (
            "configureObservabilityIfNeeded must strictly gate on `!isCaptureBatchMode`"
        )
        batch_else_body = _extract_brace_block(cfg_body, guard_match.end() - 1)
        assert "observabilityRecorder = nil" in batch_else_body
        assert "webController.observabilityRecorder = nil" in batch_else_body, (
            "configureObservabilityIfNeeded must explicitly nil out webController.observabilityRecorder in batch mode"
        )
        assert "LocalDictionaryPopoverPresenter.shared.observabilityRecorder = nil" in batch_else_body

        post_guard_body = cfg_body[guard_match.end() - 1 + len(batch_else_body) :]
        assert "webController.configureDatabaseManager(db)" in post_guard_body, (
            "configureObservabilityIfNeeded must wire webController.configureDatabaseManager(db) when not in batch mode"
        )
        assert re.search(r"webController\.observabilityRecorder\s*=\s*(?:recorder|existing)\b", post_guard_body), (
            "configureObservabilityIfNeeded must attach recorder to webController.observabilityRecorder"
        )
        assert "LocalDictionaryPopoverPresenter.shared.observabilityRecorder = recorder" in post_guard_body

        prune_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+scheduleStartupRawCapturePruneIfNeeded\b[^{]*\{"
        )
        assert re.search(r"!isCaptureBatchMode", prune_body), (
            "Startup raw_captures prune must be gated on `!isCaptureBatchMode`"
        )
        assert "priority: .utility" in prune_body or ".utility" in prune_body
        assert "pruneOldCleanRawCaptures" in prune_body

        # Parse both IELTS_CAPTURE_DIR and IELTS_CAPTURE_OUTPUT_DIR cleanly
        assert "IELTS_CAPTURE_DIR" in ctrl_raw
        assert "IELTS_CAPTURE_OUTPUT_DIR" in ctrl_raw

        # MetricKit registration in IELTSWorkbenchApp must also be gated against capture batch mode
        app_raw, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        launch_body = _extract_method_body(
            app_code, r"\bfunc\s+applicationDidFinishLaunching\b[^{]*\{"
        )
        assert "MXMetricManager.shared.add" in launch_body
        assert "IELTS_CAPTURE_DIR" in app_raw and "isCaptureBatch" in launch_body

    def test_zero_idle_polling_timers_introduced_in_owned_files(self) -> None:
        forbidden_timer_re = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        for path in OWNED_SWIFT_FILES:
            _, code = _read(path)
            rel = path.relative_to(REPO_ROOT)
            assert not forbidden_timer_re.search(code), (
                f"{rel} must not introduce polling timers"
            )

    def test_views_accept_default_nil_observability_recorder(self) -> None:
        for path in (
            VIEWS_DIR / "Review" / "ReviewView.swift",
            VIEWS_DIR / "Review" / "ListeningReviewView.swift",
            VIEWS_DIR / "Review" / "ReadingReviewView.swift",
            VIEWS_DIR / "Clips" / "VocabClipsView.swift",
            VIEWS_DIR / "Dashboard" / "DashboardView.swift",
        ):
            _, code = _read(path)
            assert re.search(
                r"observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil",
                code,
            ), f"{path.name} must accept `observabilityRecorder: ObservabilityRecorder? = nil`"

        _, sprint_code = _read(VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift")
        assert re.search(
            r"var\s+observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil",
            sprint_code,
        )

        _, main_code = _read(APP_DIR / "MainWindowView.swift")
        assert main_code.count("observabilityRecorder: controller.observabilityRecorder") >= 4, (
            "MainWindowView must wire controller.observabilityRecorder into Dashboard, Practice, Review, and Clips hosts"
        )

        practice_host_match = re.search(r"\bstruct\s+PracticeTabHost\b[^{]*\{", main_code)
        assert practice_host_match is not None, "MainWindowView must define PracticeTabHost"
        practice_host_body = _extract_brace_block(main_code, practice_host_match.end() - 1)
        assert "PracticeStudioView(" in practice_host_body
        assert "observabilityRecorder: controller.observabilityRecorder" in practice_host_body, (
            "MainWindowView.PracticeTabHost must pass observabilityRecorder: controller.observabilityRecorder into PracticeStudioView"
        )

    def test_design_system_lint_and_zero_sync_db_mutations_on_all_owned_files(self) -> None:
        for path in OWNED_SWIFT_FILES:
            rel = str(path.relative_to(REPO_ROOT))
            source = path.read_text(encoding="utf-8")
            ds_violations = lint_swift_source(source, rel)
            assert not ds_violations, (
                f"Design-system lint violations in {rel}:\n"
                + "\n".join(v.format() for v in ds_violations)
            )
            if VIEWS_DIR in path.parents:
                db_violations = find_sync_main_thread_db_mutations(source, rel)
                assert not db_violations, (
                    f"Synchronous MainActor DB mutations in {rel}:\n"
                    + "\n".join(db_violations)
                )

    def test_domain_redlines_zero_cli_llm_cloud_calls(self) -> None:
        forbidden = re.compile(
            r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)"
        )
        for path in OWNED_SWIFT_FILES:
            raw, _ = _read(path)
            assert not forbidden.search(raw), f"Domain redline violation in {path.name}"


# ---------------------------------------------------------------------------
# 2. All 11 Owned `obs_ui_events` Hook Points
# ---------------------------------------------------------------------------


class TestUIEventHooks:
    def test_tab_switch_and_window_focus_and_plan_task_hooks_in_controller(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")

        # 1. tab_switch in selectedTab setter with prev_duration_ms
        tab_block = _extract_method_body(
            ctrl_code, r"\bpublic\s+var\s+selectedTab\s*:\s*SidebarTab\s*\{"
        )
        assert ".tabSwitch" in tab_block
        assert "recordRuntimePerfCheckpoint" in tab_block
        assert '"prev_duration_ms"' in ctrl_raw

        # 2. window_focus symmetric coverage: visibility + becomeActive + resignActive
        vis_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleWindowVisibilityChanged\b[^{]*\{"
        )
        assert ".windowFocus" in vis_body

        active_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleAppDidBecomeActive\b[^{]*\{"
        )
        assert ".windowFocus" in active_body

        resign_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleAppWillResignActive\b[^{]*\{"
        )
        assert ".windowFocus" in resign_body
        assert "flushNow()" in resign_body

        # 3. plan_task_click on navigate + toggle (strictly in .success)
        nav_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleNavigateTaskTarget\b[^{]*\{"
        )
        assert ".planTaskClick" in nav_body
        assert '"resolved_found"' in ctrl_raw

        toggle_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleTogglePlanTask\b[^{]*\{"
        )
        success_idx = toggle_body.find("case .success")
        failure_idx = toggle_body.find("case .failure")
        click_idx = toggle_body.find(".planTaskClick")
        assert success_idx != -1 and failure_idx != -1 and click_idx != -1
        assert success_idx < click_idx < failure_idx, (
            "plan_task_click toggle telemetry must only emit inside `.success` (never on rollback failure)"
        )

    def test_review_dwell_test_open_and_test_leave_hooks(self) -> None:
        review_raw, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        dwell_body = _extract_class_body(review_code, "ReviewDwellTracker")

        assert ".testOpen" in dwell_body
        assert ".testLeave" in dwell_body
        assert "ProcessInfo.processInfo.systemUptime" in dwell_body
        assert "pauseForAppResign" in dwell_body
        assert "resumeForAppActive" in dwell_body
        assert "setWindowVisibility" in dwell_body
        assert "ObservabilityLifecycleBridge.shared.register" in dwell_body
        assert "app_terminate" in review_raw

        # Verify ReviewView syncs dwell across all 4 transition paths
        assert "syncActiveRecordDwell" in review_code
        assert "onChange(of: isActive)" in review_code
        assert "onChange(of: selectedSegment)" in review_code
        assert "onChange(of: activeRecordKey)" in review_code
        assert "dwellTracker.detach()" in review_code

    def test_listening_and_reading_question_part_and_transcript_hooks(self) -> None:
        l_raw, l_code = _read(VIEWS_DIR / "Review" / "ListeningReviewView.swift")
        assert ".partSwitch" in l_code
        assert ".questionClick" in l_code
        assert ".transcriptBlockClick" in l_code
        for trigger in ('"card"', '"number"', '"marker"', '"keyboard"', '"deep_link"', '"paraphrase"'):
            assert trigger in l_raw, f"ListeningReviewView missing question_click trigger {trigger}"
        assert '"timestamp"' in l_raw and '"block"' in l_raw

        # Auto-initial selection must NOT emit question_click
        ensure_body = _extract_method_body(l_code, r"\bfunc\s+ensureValidSelection\b[^{]*\{")
        assert "selectQuestion(" not in ensure_body and "recordQuestionClick(" not in ensure_body

        capture_scroll_body = _extract_method_body(
            l_code, r"\bfunc\s+applyCaptureScrollToCards\b[^{]*\{"
        )
        assert "trigger: nil" in capture_scroll_body

        r_raw, r_code = _read(VIEWS_DIR / "Review" / "ReadingReviewView.swift")
        assert ".partSwitch" in r_code
        assert ".questionClick" in r_code
        assert ".transcriptBlockClick" in r_code
        for trigger in ('"card"', '"number"', '"keyboard"', '"deep_link"', '"paraphrase"'):
            assert trigger in r_raw, f"ReadingReviewView missing question_click trigger {trigger}"
        assert '"passage_block"' in r_raw

        r_ensure_body = _extract_method_body(r_code, r"\bfunc\s+ensureValidSelection\b[^{]*\{")
        assert "selectQuestion(" not in r_ensure_body and "recordQuestionClick(" not in r_ensure_body

        r_capture_scroll_body = _extract_method_body(
            r_code, r"\bfunc\s+applyCaptureScrollToCards\b[^{]*\{"
        )
        assert "trigger: nil" in r_capture_scroll_body

    def test_clip_open_clip_recall_and_dict_lookup_hooks(self) -> None:
        _, clips_code = _read(VIEWS_DIR / "Clips" / "VocabClipsView.swift")
        select_body = _extract_method_body(clips_code, r"\bfunc\s+selectClip\b[^{]*\{")
        guard_idx = select_body.find("guard selectedClip?.id != targetClipId")
        emit_idx = select_body.find(".clipOpen")
        assert guard_idx != -1 and emit_idx != -1 and guard_idx < emit_idx, (
            "clip_open must fire in selectClip AFTER guarding against redundant re-selection"
        )

        sprint_raw, sprint_code = _read(VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift")
        commit_body = _extract_method_body(sprint_code, r"\bfunc\s+commitJudgment\b[^{]*\{")
        assert ".clipRecall" in commit_body
        # Must emit inside `.success(let persisted)`, never in `.failure`
        failure_idx = commit_body.find("case .failure")
        recall_idx = commit_body.find(".clipRecall")
        assert recall_idx != -1 and failure_idx != -1 and recall_idx < failure_idx
        for meta_key in (
            '"clip_id"',
            '"passed"',
            '"mode"',
            '"hint_level"',
            '"is_override"',
            '"is_spot_check"',
            '"is_early_cooldown"',
            '"promoted"',
            '"demoted"',
        ):
            assert meta_key in sprint_raw, f"clip_recall missing meta key {meta_key}"

        dict_raw, dict_code = _read(VIEWS_DIR / "Shared" / "LocalDictionaryPopover.swift")
        assert ".dictLookup" in dict_code
        for meta_key in ('"term"', '"found"', '"cache_hit"', '"lookup_ms"', '"opened_dict_app"'):
            assert meta_key in dict_raw, f"dict_lookup missing meta key {meta_key}"


# ---------------------------------------------------------------------------
# 3. Listening Audio Play Spans & Teardown Ordering
# ---------------------------------------------------------------------------


class TestListeningAudioPlaySpans:
    def test_zero_recorder_or_db_writes_inside_5hz_periodic_time_observer(self) -> None:
        _, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        match = re.search(r"addPeriodicTimeObserver\s*\([^{]*\{", audio_code)
        assert match is not None, "ListeningAudioController must install addPeriodicTimeObserver"
        tick_block = _extract_brace_block(audio_code, match.end() - 1)

        for forbidden in (
            "observabilityRecorder",
            "recordAudioSpan",
            "insertObservabilityBatch",
            "flushActiveSpan",
            "onAudioPlaySpanCompleted",
        ):
            assert forbidden not in tick_block, (
                f"5Hz periodic time observer must NEVER directly invoke `{forbidden}`"
            )

    def test_scrub_preview_flushes_active_span_before_overwriting_current_time(self) -> None:
        _, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        scrub_body = _extract_method_body(audio_code, r"\bfunc\s+scrubPreview\b[^{]*\{")
        first_tick_guard = scrub_body.find("pendingScrubTargetSeconds == nil")
        flush_idx = scrub_body.find("flushActiveSpan()")
        set_time_idx = scrub_body.find("setCurrentTime(clamped)")
        assert first_tick_guard != -1 and flush_idx != -1 and set_time_idx != -1
        assert first_tick_guard < flush_idx < set_time_idx, (
            "scrubPreview must flush activeSpan on the first drag tick BEFORE setCurrentTime(clamped) overwrites currentTime"
        )

    def test_audio_span_flushed_on_pause_seek_rate_part_end_error_and_teardown(self) -> None:
        audio_raw, audio_code = _read(
            VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift"
        )

        # Pause flushes BEFORE player?.pause()
        pause_body = _extract_method_body(audio_code, r"\bfunc\s+pause\b[^{]*\{")
        assert pause_body.find("flushActiveSpan()") < pause_body.find("player?.pause()")

        # Seek flushes BEFORE setCurrentTime(clamped)
        seek_body = _extract_method_body(audio_code, r"\bfunc\s+seek\b[^{]*\{")
        assert seek_body.find("flushActiveSpan()") < seek_body.find("setCurrentTime(clamped)")

        # Teardown flushes BEFORE cleanupBox.cleanupOnMain()
        teardown_body = _extract_method_body(audio_code, r"\bfunc\s+teardownPlayer\b[^{]*\{")
        assert teardown_body.find("flushActiveSpan()") < teardown_body.find("cleanupBox.cleanupOnMain()")

        # Rate change flushes old span before changing player?.rate and reopens with rate_change
        rate_block = _extract_method_body(
            audio_code, r"@Published\s+public\s+var\s+playbackRate\s*:\s*Float\s*\{"
        )
        assert rate_block.find("flushActiveSpan") < rate_block.find("player?.rate = normalized")
        assert "openActiveSpan" in rate_block
        assert '"rate_change"' in audio_raw

        # Natural combined-audio part boundary splits span
        sync_part_body = _extract_method_body(
            audio_code, r"\bfunc\s+syncActivePartForCurrentTime\b[^{]*\{"
        )
        assert "flushActiveSpan" in sync_part_body and "openActiveSpan" in sync_part_body
        assert '"part_boundary"' in audio_raw and '"playback_boundary"' in audio_raw

        # Finish & error observers flush before clearing isPlaying
        attach_body = _extract_method_body(audio_code, r"\bfunc\s+attachObservers\b[^{]*\{")
        assert attach_body.count("flushActiveSpan") >= 3, (
            "attachObservers must flush activeSpan on .failed KVO, DidPlayToEndTime, and FailedToPlayToEndTime"
        )

        # Termination hook registered via ObservabilityLifecycleBridge
        assert "ObservabilityLifecycleBridge.shared.register" in audio_code
        assert "flushActiveSpanForTermination" in audio_code

    def test_listening_review_on_disappear_cleans_up_before_clearing_span_callback(self) -> None:
        _, l_code = _read(VIEWS_DIR / "Review" / "ListeningReviewView.swift")
        disappear_match = re.search(r"\.onDisappear\s*\{", l_code)
        assert disappear_match is not None
        disappear_body = _extract_brace_block(l_code, disappear_match.end() - 1)

        cleanup_idx = disappear_body.find("audioController.cleanup()")
        clear_span_cb_idx = disappear_body.find("audioController.onAudioPlaySpanCompleted = nil")
        clear_part_cb_idx = disappear_body.find("audioController.onPartSwitched = nil")
        assert cleanup_idx != -1 and clear_span_cb_idx != -1 and clear_part_cb_idx != -1
        assert cleanup_idx < clear_span_cb_idx, (
            "ListeningReviewView.onDisappear MUST call audioController.cleanup() BEFORE clearing onAudioPlaySpanCompleted = nil"
        )
        assert cleanup_idx < clear_part_cb_idx

        # Also verify wirePlaybackClockSync runs before configure/selectQuestion in loadData
        load_body = _extract_method_body(l_code, r"\bfunc\s+loadData\b[^{]*\{")
        wire_idx = load_body.find("wirePlaybackClockSync(")
        cfg_idx = load_body.find("audioController.configure(")
        assert wire_idx != -1 and cfg_idx != -1 and wire_idx < cfg_idx
        assert "logId: built.logId" in load_body


# ---------------------------------------------------------------------------
# 4. Launch Timing, Lifecycle Flush, MetricKit & RuntimePerfSampler
# ---------------------------------------------------------------------------


class TestLaunchLifecycleMetricKitAndPerf:
    def test_all_seven_launch_and_resume_markers_instrumented(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        app_raw, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        main_raw, main_code = _read(APP_DIR / "MainWindowView.swift")

        # pre_main_ms via RuntimePerfSampler.elapsedSinceProcessStartMs() in main entry
        assert "RuntimePerfSampler.elapsedSinceProcessStartMs()" in ctrl_code
        assert "WorkbenchLaunchClock.markMainEntryIfNeeded()" in app_code
        assert "WorkbenchLaunchClock.markDidFinishLaunchingIfNeeded()" in app_code

        # first_frame_ms once-only on initial window attach via CATransaction
        apply_once_body = _extract_method_body(main_code, r"\bfunc\s+applyOnce\b[^{]*\{")
        assert "hasScheduledFirstFrame" in apply_once_body
        assert "CATransaction.setCompletionBlock" in apply_once_body
        assert "notifyFirstFrameRendered()" in apply_once_body

        # All 7 metric names recorded
        assert "ObsPerfMetricName.preMainMs" in ctrl_code
        assert '"did_finish_launching_ms"' in ctrl_raw
        assert "ObsPerfMetricName.firstFrameMs" in ctrl_code
        assert '"db_open_ms"' in ctrl_raw
        assert '"initial_query_ms"' in ctrl_raw
        assert "ObsPerfMetricName.ttiMs" in ctrl_code
        assert "ObsPerfMetricName.warmResumeMs" in ctrl_code

        # warm_resume_ms gated on >= 2.0s away
        become_active_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+handleAppDidBecomeActive\b[^{]*\{"
        )
        assert ">= 2.0" in become_active_body
        assert "warmResume" in become_active_body

    def test_app_delegate_lifecycle_flush_and_500ms_termination_guard(self) -> None:
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        delegate_body = _extract_class_body(app_code, "WorkbenchAppDelegate")

        assert re.search(r"weak\s+var\s+controller\s*:\s*WorkbenchController\?", delegate_body), (
            "WorkbenchAppDelegate must hold weak reference to WorkbenchController"
        )
        assert "func applicationWillResignActive" in delegate_body
        assert "handleAppWillResignActive()" in delegate_body

        term_body = _extract_method_body(
            delegate_body, r"\bfunc\s+applicationShouldTerminate\b[^{]*\{"
        )
        assert "prepareForTerminationOnMainActor()" in term_body
        assert "collectTerminationPerfSamplesAndFlush()" in term_body
        assert ".terminateLater" in term_body
        assert ".milliseconds(500)" in term_body
        assert "reply(toApplicationShouldTerminate: true)" in term_body

        will_term_body = _extract_method_body(
            delegate_body, r"\bfunc\s+applicationWillTerminate\b[^{]*\{"
        )
        assert "flushSynchronouslyForTermination()" in will_term_body

    def test_metrickit_subscriber_handles_metric_and_diagnostic_payloads_off_main_actor(self) -> None:
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        assert "import MetricKit" in app_code

        sub_header = re.search(
            r"\bclass\s+WorkbenchMetricKitSubscriber\b([^{]*)\{", app_code
        )
        assert sub_header is not None
        assert "MXMetricManagerSubscriber" in sub_header.group(1)

        sub_body = _extract_class_body(app_code, "WorkbenchMetricKitSubscriber")
        assert re.search(r"func\s+didReceive\s*\(\s*_\s+\w+\s*:\s*\[MXMetricPayload\]\s*\)", sub_body)
        assert re.search(r"func\s+didReceive\s*\(\s*_\s+\w+\s*:\s*\[MXDiagnosticPayload\]\s*\)", sub_body)
        assert "MainActor" not in sub_body, (
            "WorkbenchMetricKitSubscriber callbacks must run off MainActor without touching MainActor"
        )
        assert "DispatchQueue.main" not in sub_body

        # Registered on launch and removed on terminate
        delegate_body = _extract_class_body(app_code, "WorkbenchAppDelegate")
        assert "MXMetricManager.shared.add(" in delegate_body
        assert "MXMetricManager.shared.remove(" in delegate_body

    def test_event_driven_runtime_perf_sampler_checkpoints_and_cooldown(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")

        for checkpoint in (
            '"launch_tti"',
            '"tab_switch"',
            '"capture_complete"',
            '"memory_pressure"',
            '"app_resign_active"',
            '"app_terminate"',
        ):
            assert checkpoint in ctrl_raw, (
                f"WorkbenchController missing RuntimePerfSampler checkpoint {checkpoint}"
            )

        # Memory pressure reuses existing memoryPressureSource and bypasses cooldown
        mem_body = _extract_method_body(ctrl_code, r"\bfunc\s+handleMemoryPressure\b[^{]*\{")
        assert "recordRuntimePerfCheckpoint(" in mem_body
        assert "bypassCooldown: true" in mem_body

        # Cooldown >= 30s and runs on .utility QoS
        checkpoint_body = _extract_method_body(
            ctrl_code, r"\bfunc\s+recordRuntimePerfCheckpoint\b[^{]*\{"
        )
        assert "perfSampleCooldownSeconds" in checkpoint_body
        assert "priority: .utility" in checkpoint_body
        assert re.search(r"perfSampleCooldownSeconds\s*:\s*TimeInterval\s*=\s*30\.0", ctrl_code)

        # DB/WAL stat() file sizes sampled off MainActor
        collect_body = _extract_method_body(
            ctrl_code, r"\bnonisolated\s+static\s+func\s+collectRuntimePerfDrafts\b[^{]*\{"
        )
        assert "RuntimePerfSampler.shared.sample" in collect_body
        assert "statFileSizeBytes" in collect_body
        assert '"db_file_bytes"' in ctrl_raw and '"db_wal_bytes"' in ctrl_raw

    def test_unified_memory_pressure_wiring_single_source_and_capture_autoreleasepool(self) -> None:
        # 1. ViewsMemoryCacheRegistry exposes public shared/purgeAll and has ZERO duplicate pressure listener
        registry_path = VIEWS_DIR / "DesignSystem" / "ViewsMemoryCacheRegistry.swift"
        _, reg_code = _read(registry_path)
        assert re.search(r"\bpublic\s+final\s+class\s+ViewsMemoryCacheRegistry\b", reg_code), (
            "ViewsMemoryCacheRegistry must be public"
        )
        assert re.search(r"\bpublic\s+static\s+let\s+shared\s*=\s*ViewsMemoryCacheRegistry\(\)", reg_code), (
            "ViewsMemoryCacheRegistry.shared must be public"
        )
        assert re.search(r"\bpublic\s+func\s+purgeAll\s*\(\s*\)", reg_code), (
            "ViewsMemoryCacheRegistry.purgeAll() must be public"
        )
        assert "DispatchSource.makeMemoryPressureSource" not in reg_code, (
            "ViewsMemoryCacheRegistry must not register a duplicate DispatchSourceMemoryPressure listener"
        )

        # 2. Exactly ONE DispatchSource.makeMemoryPressureSource across the entire app/Sources/ tree
        app_sources_root = REPO_ROOT / "app" / "Sources"
        pressure_hits: list[str] = []
        for swift_file in sorted(app_sources_root.rglob("*.swift")):
            _, code = _read(swift_file)
            for match in re.finditer(r"DispatchSource\.makeMemoryPressureSource\s*\(", code):
                line_no = code.count("\n", 0, match.start()) + 1
                pressure_hits.append(f"{swift_file.relative_to(REPO_ROOT)}:{line_no}")
        assert len(pressure_hits) == 1, (
            f"Expected exactly 1 DispatchSource.makeMemoryPressureSource across app/Sources/, found {pressure_hits}"
        )
        assert pressure_hits[0].startswith("app/Sources/App/WorkbenchController.swift:")

        # 3. WorkbenchController.handleMemoryPressure() purges ALL 4 layers + records perf checkpoint
        _, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        mem_body = _extract_method_body(ctrl_code, r"\bfunc\s+handleMemoryPressure\b[^{]*\{")
        assert "webController.handleMemoryPressure()" in mem_body
        assert "AttachmentStore.purgeAllMemoryCaches()" in mem_body
        assert "invalidateReadCache()" in mem_body
        assert "ViewsMemoryCacheRegistry.shared.purgeAll()" in mem_body
        assert "recordRuntimePerfCheckpoint(" in mem_body and "bypassCooldown: true" in mem_body

        # 4. WorkbenchCaptureCoordinator.captureCompositedWindowPNG wraps bitmap/PNG work in autoreleasepool
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        capture_png_body = _extract_method_body(
            app_code, r"\bfunc\s+captureCompositedWindowPNG\b[^{]*\{"
        )
        assert "autoreleasepool" in capture_png_body, (
            "captureCompositedWindowPNG must wrap Retina bitmap & PNG encoding in autoreleasepool"
        )
