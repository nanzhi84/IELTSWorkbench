"""Stage 1 UI Events, Listening Audio Play Spans & Runtime Perf Observability test suite."""

from __future__ import annotations

import re
from pathlib import Path

from conftest import (
    APP_SOURCES,
    REPO_ROOT,
    VIEWS_DIR,
    extract_brace_block,
    extract_class_body,
    extract_method_body,
    line_number_at,
)
from test_design_system_lint import strip_swift_comments_and_strings

APP_DIR = APP_SOURCES / "App"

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


class TestObservabilityArchitectureInvariants:
    def test_recorder_never_published_or_observed_object(self) -> None:
        for path in OWNED_SWIFT_FILES:
            _, code = _read(path)
            rel = path.relative_to(REPO_ROOT)
            for pat, msg in (
                (r"@Published[^\n]*\bobservabilityRecorder\b", "@Published"),
                (r"@ObservedObject[^\n]*\bobservabilityRecorder\b", "@ObservedObject"),
                (r"@StateObject[^\n]*\bObservabilityRecorder\b", "@StateObject"),
            ):
                assert not re.search(pat, code), f"{rel} must NEVER mark observabilityRecorder as {msg}"

        _, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        assert re.search(
            r"public\s+private\(set\)\s+var\s+observabilityRecorder\s*:\s*ObservabilityRecorder\?",
            ctrl_code,
        )

    def test_transient_tracking_boxes_are_non_observed_reference_types(self) -> None:
        for path, cls_name in (
            (VIEWS_DIR / "Review" / "ReviewView.swift", "ReviewDwellTracker"),
            (VIEWS_DIR / "Review" / "ReadingReviewView.swift", "ReadingPartTrackingBox"),
        ):
            _, code = _read(path)
            header = re.search(rf"\bclass\s+{cls_name}\b([^{{]*)\{{", code)
            assert header is not None, f"{path.name} must define {cls_name}"
            assert "ObservableObject" not in header.group(1), f"{cls_name} must NOT conform to ObservableObject"
            assert "@Published" not in extract_class_body(code, cls_name), f"{cls_name} must have zero @Published fields"

    def test_capture_batch_mode_gates_all_telemetry_and_raw_prune(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        cfg_body = extract_method_body(ctrl_code, r"\bfunc\s+configureObservabilityIfNeeded\b[^{]*\{")
        guard_match = re.search(r"guard\s+!isCaptureBatchMode\s+else\s*\{", cfg_body)
        assert guard_match is not None, "configureObservabilityIfNeeded must strictly gate on `!isCaptureBatchMode`"
        batch_else = extract_brace_block(cfg_body, guard_match.end() - 1)
        for token in (
            "observabilityRecorder = nil",
            "webController.observabilityRecorder = nil",
            "LocalDictionaryPopoverPresenter.shared.observabilityRecorder = nil",
        ):
            assert token in batch_else

        post_guard = cfg_body[guard_match.end() - 1 + len(batch_else) :]
        assert "webController.configureDatabaseManager(db)" in post_guard
        assert re.search(r"webController\.observabilityRecorder\s*=\s*(?:recorder|existing)\b", post_guard)
        assert "LocalDictionaryPopoverPresenter.shared.observabilityRecorder = recorder" in post_guard

        prune_body = extract_method_body(ctrl_code, r"\bfunc\s+scheduleStartupRawCapturePruneIfNeeded\b[^{]*\{")
        assert "!isCaptureBatchMode" in prune_body
        assert ".utility" in prune_body
        assert "pruneOldCleanRawCaptures" in prune_body
        assert "IELTS_CAPTURE_DIR" in ctrl_raw and "IELTS_CAPTURE_OUTPUT_DIR" in ctrl_raw

        app_raw, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        launch_body = extract_method_body(app_code, r"\bfunc\s+applicationDidFinishLaunching\b[^{]*\{")
        assert "MXMetricManager.shared.add" in launch_body
        assert "IELTS_CAPTURE_DIR" in app_raw and "isCaptureBatch" in launch_body

    def test_zero_idle_polling_timers_introduced_in_owned_files(self) -> None:
        forbidden = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        for path in OWNED_SWIFT_FILES:
            _, code = _read(path)
            assert not forbidden.search(code), f"{path.relative_to(REPO_ROOT)} must not introduce polling timers"

    def test_views_accept_default_nil_observability_recorder(self) -> None:
        for path in (
            VIEWS_DIR / "Review" / "ReviewView.swift",
            VIEWS_DIR / "Review" / "ListeningReviewView.swift",
            VIEWS_DIR / "Review" / "ReadingReviewView.swift",
            VIEWS_DIR / "Clips" / "VocabClipsView.swift",
            VIEWS_DIR / "Dashboard" / "DashboardView.swift",
        ):
            _, code = _read(path)
            assert re.search(r"observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil", code), (
                f"{path.name} must accept `observabilityRecorder: ObservabilityRecorder? = nil`"
            )

        _, sprint_code = _read(VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift")
        assert re.search(r"var\s+observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil", sprint_code)

        _, main_code = _read(APP_DIR / "MainWindowView.swift")
        assert main_code.count("observabilityRecorder: controller.observabilityRecorder") >= 4
        practice_host_match = re.search(r"\bstruct\s+PracticeTabHost\b[^{]*\{", main_code)
        assert practice_host_match is not None
        practice_host_body = extract_brace_block(main_code, practice_host_match.end() - 1)
        assert "PracticeStudioView(" in practice_host_body
        assert "observabilityRecorder: controller.observabilityRecorder" in practice_host_body

    def test_domain_redlines_zero_cli_llm_cloud_calls(self) -> None:
        forbidden = re.compile(r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)")
        for path in OWNED_SWIFT_FILES:
            raw, _ = _read(path)
            assert not forbidden.search(raw), f"Domain redline violation in {path.name}"


class TestUIEventHooks:
    def test_tab_switch_and_window_focus_and_plan_task_hooks_in_controller(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        tab_block = extract_method_body(ctrl_code, r"\bpublic\s+var\s+selectedTab\s*:\s*SidebarTab\s*\{")
        assert ".tabSwitch" in tab_block and "recordRuntimePerfCheckpoint" in tab_block
        assert '"prev_duration_ms"' in ctrl_raw

        assert ".windowFocus" in extract_method_body(ctrl_code, r"\bfunc\s+handleWindowVisibilityChanged\b[^{]*\{")
        assert ".windowFocus" in extract_method_body(ctrl_code, r"\bfunc\s+handleAppDidBecomeActive\b[^{]*\{")
        resign_body = extract_method_body(ctrl_code, r"\bfunc\s+handleAppWillResignActive\b[^{]*\{")
        assert ".windowFocus" in resign_body and "flushNow()" in resign_body

        assert ".planTaskClick" in extract_method_body(ctrl_code, r"\bfunc\s+handleNavigateTaskTarget\b[^{]*\{")
        assert '"resolved_found"' in ctrl_raw

        toggle_body = extract_method_body(ctrl_code, r"\bfunc\s+handleTogglePlanTask\b[^{]*\{")
        s_idx, c_idx, f_idx = toggle_body.find("case .success"), toggle_body.find(".planTaskClick"), toggle_body.find("case .failure")
        assert -1 not in (s_idx, c_idx, f_idx) and s_idx < c_idx < f_idx

    def test_review_dwell_test_open_and_test_leave_hooks(self) -> None:
        review_raw, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        dwell_body = extract_class_body(review_code, "ReviewDwellTracker")
        for token in (
            ".testOpen", ".testLeave", "ProcessInfo.processInfo.systemUptime",
            "pauseForAppResign", "resumeForAppActive", "setWindowVisibility",
            "ObservabilityLifecycleBridge.shared.register",
        ):
            assert token in dwell_body
        assert "app_terminate" in review_raw
        for token in (
            "syncActiveRecordDwell", "onChange(of: isActive)", "onChange(of: selectedSegment)",
            "onChange(of: activeRecordKey)", "dwellTracker.detach()",
        ):
            assert token in review_code

    def test_listening_and_reading_question_part_and_transcript_hooks(self) -> None:
        specs = [
            (
                VIEWS_DIR / "Review" / "ListeningReviewView.swift",
                ('"card"', '"number"', '"marker"', '"keyboard"', '"deep_link"', '"paraphrase"'),
                ('"timestamp"', '"block"'),
            ),
            (
                VIEWS_DIR / "Review" / "ReadingReviewView.swift",
                ('"card"', '"number"', '"keyboard"', '"deep_link"', '"paraphrase"'),
                ('"passage_block"',),
            ),
        ]
        for path, triggers, extra_tokens in specs:
            raw, code = _read(path)
            for token in (".partSwitch", ".questionClick", ".transcriptBlockClick"):
                assert token in code
            for token in (*triggers, *extra_tokens):
                assert token in raw, f"{path.name} missing token {token}"
            ensure_body = extract_method_body(code, r"\bfunc\s+ensureValidSelection\b[^{]*\{")
            assert "selectQuestion(" not in ensure_body and "recordQuestionClick(" not in ensure_body
            assert "trigger: nil" in extract_method_body(code, r"\bfunc\s+applyCaptureScrollToCards\b[^{]*\{")

    def test_clip_open_clip_recall_and_dict_lookup_hooks(self) -> None:
        _, clips_code = _read(VIEWS_DIR / "Clips" / "VocabClipsView.swift")
        select_body = extract_method_body(clips_code, r"\bfunc\s+selectClip\b[^{]*\{")
        g_idx, e_idx = select_body.find("guard selectedClip?.id != targetClipId"), select_body.find(".clipOpen")
        assert g_idx != -1
        assert e_idx != -1
        assert g_idx < e_idx

        sprint_raw, sprint_code = _read(VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift")
        commit_body = extract_method_body(sprint_code, r"\bfunc\s+commitJudgment\b[^{]*\{")
        r_idx, f_idx = commit_body.find(".clipRecall"), commit_body.find("case .failure")
        assert r_idx != -1
        assert f_idx != -1
        assert r_idx < f_idx
        for key in (
            '"clip_id"', '"passed"', '"mode"', '"hint_level"', '"is_override"',
            '"is_spot_check"', '"is_early_cooldown"', '"promoted"', '"demoted"',
        ):
            assert key in sprint_raw, f"clip_recall missing meta key {key}"

        dict_raw, dict_code = _read(VIEWS_DIR / "Shared" / "LocalDictionaryPopover.swift")
        assert ".dictLookup" in dict_code
        for key in ('"term"', '"found"', '"cache_hit"', '"lookup_ms"', '"opened_dict_app"'):
            assert key in dict_raw, f"dict_lookup missing meta key {key}"


class TestListeningAudioPlaySpans:
    def test_zero_recorder_or_db_writes_inside_5hz_periodic_time_observer(self) -> None:
        _, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        match = re.search(r"addPeriodicTimeObserver\s*\([^{]*\{", audio_code)
        assert match is not None
        tick_block = extract_brace_block(audio_code, match.end() - 1)
        for forbidden in (
            "observabilityRecorder", "recordAudioSpan", "insertObservabilityBatch",
            "flushActiveSpan", "onAudioPlaySpanCompleted",
        ):
            assert forbidden not in tick_block

    def test_scrub_preview_flushes_active_span_before_overwriting_current_time(self) -> None:
        _, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        body = extract_method_body(audio_code, r"\bfunc\s+scrubPreview\b[^{]*\{")
        g, f, s = body.find("pendingScrubTargetSeconds == nil"), body.find("flushActiveSpan()"), body.find("setCurrentTime(clamped)")
        assert -1 not in (g, f, s) and g < f < s

    def test_audio_span_flushed_on_pause_seek_rate_part_end_error_and_teardown(self) -> None:
        audio_raw, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        for pat, before_tok, after_tok in (
            (r"\bfunc\s+pause\b[^{]*\{", "flushActiveSpan()", "player?.pause()"),
            (r"\bfunc\s+seek\b[^{]*\{", "flushActiveSpan()", "setCurrentTime(clamped)"),
            (r"\bfunc\s+teardownPlayer\b[^{]*\{", "flushActiveSpan()", "cleanupBox.cleanupOnMain()"),
            (r"@Published\s+public\s+var\s+playbackRate\s*:\s*Float\s*\{", "flushActiveSpan", "player?.rate = normalized"),
        ):
            body = extract_method_body(audio_code, pat)
            assert body.find(before_tok) < body.find(after_tok)

        rate_block = extract_method_body(audio_code, r"@Published\s+public\s+var\s+playbackRate\s*:\s*Float\s*\{")
        assert "openActiveSpan" in rate_block and '"rate_change"' in audio_raw

        sync_body = extract_method_body(audio_code, r"\bfunc\s+syncActivePartForCurrentTime\b[^{]*\{")
        assert "flushActiveSpan" in sync_body and "openActiveSpan" in sync_body
        assert '"part_boundary"' in audio_raw and '"playback_boundary"' in audio_raw

        assert extract_method_body(audio_code, r"\bfunc\s+attachObservers\b[^{]*\{").count("flushActiveSpan") >= 3
        assert "ObservabilityLifecycleBridge.shared.register" in audio_code
        assert "flushActiveSpanForTermination" in audio_code

    def test_listening_review_on_disappear_cleans_up_before_clearing_span_callback(self) -> None:
        _, l_code = _read(VIEWS_DIR / "Review" / "ListeningReviewView.swift")
        match = re.search(r"\.onDisappear\s*\{", l_code)
        assert match is not None
        body = extract_brace_block(l_code, match.end() - 1)
        c_idx = body.find("audioController.cleanup()")
        s_idx = body.find("audioController.onAudioPlaySpanCompleted = nil")
        p_idx = body.find("audioController.onPartSwitched = nil")
        assert -1 not in (c_idx, s_idx, p_idx)
        assert c_idx < s_idx
        assert c_idx < p_idx

        load_body = extract_method_body(l_code, r"\bfunc\s+loadData\b[^{]*\{")
        w_idx, cfg_idx = load_body.find("wirePlaybackClockSync("), load_body.find("audioController.configure(")
        assert w_idx != -1
        assert cfg_idx != -1
        assert w_idx < cfg_idx
        assert "logId: built.logId" in load_body


class TestLaunchLifecycleMetricKitAndPerf:
    def test_all_seven_launch_and_resume_markers_instrumented(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        _, main_code = _read(APP_DIR / "MainWindowView.swift")

        assert "RuntimePerfSampler.elapsedSinceProcessStartMs()" in ctrl_code
        assert "WorkbenchLaunchClock.markMainEntryIfNeeded()" in app_code
        assert "WorkbenchLaunchClock.markDidFinishLaunchingIfNeeded()" in app_code

        apply_once = extract_method_body(main_code, r"\bfunc\s+applyOnce\b[^{]*\{")
        for token in ("hasScheduledFirstFrame", "CATransaction.setCompletionBlock", "notifyFirstFrameRendered()"):
            assert token in apply_once

        for token in (
            "ObsPerfMetricName.preMainMs", "ObsPerfMetricName.firstFrameMs",
            "ObsPerfMetricName.ttiMs", "ObsPerfMetricName.warmResumeMs",
        ):
            assert token in ctrl_code
        for raw_token in ('"did_finish_launching_ms"', '"db_open_ms"', '"initial_query_ms"'):
            assert raw_token in ctrl_raw

        become_active = extract_method_body(ctrl_code, r"\bfunc\s+handleAppDidBecomeActive\b[^{]*\{")
        assert ">= 2.0" in become_active and "warmResume" in become_active

    def test_app_delegate_lifecycle_flush_and_500ms_termination_guard(self) -> None:
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        delegate = extract_class_body(app_code, "WorkbenchAppDelegate")
        assert re.search(r"weak\s+var\s+controller\s*:\s*WorkbenchController\?", delegate)
        assert "func applicationWillResignActive" in delegate and "handleAppWillResignActive()" in delegate

        term_body = extract_method_body(delegate, r"\bfunc\s+applicationShouldTerminate\b[^{]*\{")
        for token in (
            "prepareForTerminationOnMainActor()", "collectTerminationPerfSamplesAndFlush()",
            ".terminateLater", ".milliseconds(500)", "reply(toApplicationShouldTerminate: true)",
        ):
            assert token in term_body
        assert "flushSynchronouslyForTermination()" in extract_method_body(
            delegate, r"\bfunc\s+applicationWillTerminate\b[^{]*\{"
        )

    def test_metrickit_subscriber_handles_metric_and_diagnostic_payloads_off_main_actor(self) -> None:
        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        assert "import MetricKit" in app_code
        header = re.search(r"\bclass\s+WorkbenchMetricKitSubscriber\b([^{]*)\{", app_code)
        assert header is not None and "MXMetricManagerSubscriber" in header.group(1)

        sub_body = extract_class_body(app_code, "WorkbenchMetricKitSubscriber")
        assert re.search(r"func\s+didReceive\s*\(\s*_\s+\w+\s*:\s*\[MXMetricPayload\]\s*\)", sub_body)
        assert re.search(r"func\s+didReceive\s*\(\s*_\s+\w+\s*:\s*\[MXDiagnosticPayload\]\s*\)", sub_body)
        assert "MainActor" not in sub_body and "DispatchQueue.main" not in sub_body

        delegate = extract_class_body(app_code, "WorkbenchAppDelegate")
        assert "MXMetricManager.shared.add(" in delegate and "MXMetricManager.shared.remove(" in delegate

    def test_event_driven_runtime_perf_sampler_checkpoints_and_cooldown(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        for cp in (
            '"launch_tti"', '"tab_switch"', '"capture_complete"',
            '"memory_pressure"', '"app_resign_active"', '"app_terminate"',
        ):
            assert cp in ctrl_raw, f"WorkbenchController missing RuntimePerfSampler checkpoint {cp}"

        mem_body = extract_method_body(ctrl_code, r"\bfunc\s+handleMemoryPressure\b[^{]*\{")
        assert "recordRuntimePerfCheckpoint(" in mem_body and "bypassCooldown: true" in mem_body

        cp_body = extract_method_body(ctrl_code, r"\bfunc\s+recordRuntimePerfCheckpoint\b[^{]*\{")
        assert "perfSampleCooldownSeconds" in cp_body and "priority: .utility" in cp_body
        assert re.search(r"perfSampleCooldownSeconds\s*:\s*TimeInterval\s*=\s*30\.0", ctrl_code)

        collect_body = extract_method_body(ctrl_code, r"\bnonisolated\s+static\s+func\s+collectRuntimePerfDrafts\b[^{]*\{")
        assert "RuntimePerfSampler.shared.sample" in collect_body and "statFileSizeBytes" in collect_body
        assert '"db_file_bytes"' in ctrl_raw and '"db_wal_bytes"' in ctrl_raw

    def test_unified_memory_pressure_wiring_single_source_and_capture_autoreleasepool(self) -> None:
        _, reg_code = _read(VIEWS_DIR / "DesignSystem" / "ViewsMemoryCacheRegistry.swift")
        for pat in (
            r"\bpublic\s+final\s+class\s+ViewsMemoryCacheRegistry\b",
            r"\bpublic\s+static\s+let\s+shared\s*=\s*ViewsMemoryCacheRegistry\(\)",
            r"\bpublic\s+func\s+purgeAll\s*\(\s*\)",
        ):
            assert re.search(pat, reg_code)
        assert "DispatchSource.makeMemoryPressureSource" not in reg_code

        pressure_hits = [
            f"{swift_file.relative_to(REPO_ROOT)}:{line_number_at(code, m.start())}"
            for swift_file in sorted(APP_SOURCES.rglob("*.swift"))
            for code in (_read(swift_file)[1],)
            for m in re.finditer(r"DispatchSource\.makeMemoryPressureSource\s*\(", code)
        ]
        assert len(pressure_hits) == 1, f"Expected 1 DispatchSource.makeMemoryPressureSource, found {pressure_hits}"
        assert pressure_hits[0].startswith("app/Sources/App/WorkbenchController.swift:")

        _, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        mem_body = extract_method_body(ctrl_code, r"\bfunc\s+handleMemoryPressure\b[^{]*\{")
        for token in (
            "webController.handleMemoryPressure()", "AttachmentStore.purgeAllMemoryCaches()",
            "invalidateReadCache()", "ViewsMemoryCacheRegistry.shared.purgeAll()",
            "recordRuntimePerfCheckpoint(", "bypassCooldown: true",
        ):
            assert token in mem_body

        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        assert "autoreleasepool" in extract_method_body(app_code, r"\bfunc\s+captureCompositedWindowPNG\b[^{]*\{")
