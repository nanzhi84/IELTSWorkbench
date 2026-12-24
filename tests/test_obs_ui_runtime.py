from __future__ import annotations

from datetime import datetime
import json
import os
import re
import sqlite3
import subprocess
from pathlib import Path

from conftest import (
    APP_SOURCES,
    BUILD_DIR,
    REPO_ROOT,
    VIEWS_DIR,
    compile_and_run_swift,
    extract_brace_block,
    extract_class_body,
    extract_method_body,
    init_db,
    line_number_at,
    open_conn,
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
        assert "IELTS_CAPTURE_DIR" in ctrl_raw and "IELTS_CAPTURE_OUTPUT_DIR" not in ctrl_raw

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
    def test_tab_switch_and_window_focus_and_dashboard_closed_loop_hooks_in_controller(self) -> None:
        ctrl_raw, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        tab_prop = extract_method_body(ctrl_code, r"\bpublic\s+var\s+selectedTab\s*:\s*SidebarTab\s*\{")
        assert "selectTab(" in tab_prop
        tab_block = extract_method_body(ctrl_code, r"\bpublic\s+func\s+selectTab\s*\([^{]*\{")
        assert ".tabSwitch" in tab_block and "recordRuntimePerfCheckpoint" in tab_block
        assert "durationMs: prevDurationMs" in tab_block
        assert '"prev_duration_ms"' not in ctrl_raw

        assert ".windowFocus" in extract_method_body(ctrl_code, r"\bfunc\s+handleWindowVisibilityChanged\b[^{]*\{")
        assert ".windowFocus" in extract_method_body(ctrl_code, r"\bfunc\s+handleAppDidBecomeActive\b[^{]*\{")
        resign_body = extract_method_body(ctrl_code, r"\bfunc\s+handleAppWillResignActive\b[^{]*\{")
        assert ".windowFocus" in resign_body and "flushNow()" in resign_body

        practice_body = extract_method_body(ctrl_code, r"\bfunc\s+openPracticeFromDashboard\s*\(\s*skill\s*:\s*Skill\s*\)[^{]*\{")
        assert ".dashboardAction" in practice_body
        assert "entityId: skill.rawValue" in practice_body
        assert "webController.openCambridgePractice(skill: skill)" in practice_body
        assert "selectedTab = .practice" in practice_body
        assert '"dashboard_practice"' in ctrl_raw and '"open_practice"' in ctrl_raw

        pending_body = extract_method_body(ctrl_code, r"\bfunc\s+openPendingReviewItem\b[^{]*\{")
        assert ".dashboardAction" in pending_body and "applyReviewTargetNavigation(" in pending_body
        assert "selectedTab = .review" in pending_body

        clips_body = extract_method_body(ctrl_code, r"\bfunc\s+openClipsFromDashboard\b[^{]*\{")
        assert ".dashboardAction" in clips_body and "selectedTab = .clips" in clips_body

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
        for key in ('"term"', '"found"', '"cache_hit"', '"opened_dict_app"'):
            assert key in dict_raw, f"dict_lookup missing meta key {key}"
        assert '"lookup_ms"' not in dict_raw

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
        will_term_body = extract_method_body(delegate, r"\bfunc\s+applicationWillTerminate\b[^{]*\{")
        assert "shutdownForTermination()" in will_term_body

        _, ctrl_code = _read(APP_DIR / "WorkbenchController.swift")
        shutdown_body = extract_method_body(ctrl_code, r"\bfunc\s+shutdownForTermination\b[^{]*\{")
        for token in (
            "prepareForTerminationOnMainActor()",
            "webController.tearDown()",
            "flushSynchronouslyForTermination(includeSQLiteCacheHitRates: true)",
            "recordSessionEndSynchronouslyIfNeeded()",
        ):
            assert token in shutdown_body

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
        assert "RuntimePerfSampler.shared.sample(" in collect_body
        assert "RuntimePerfSampler.shared.sampleDatabaseStorage(" in collect_body
        assert "statFileSizeBytes" not in collect_body
        sampler_raw, _ = _read(APP_SOURCES / "Data" / "RuntimePerfSampler.swift")
        assert '"db_file_bytes"' in sampler_raw and '"db_wal_bytes"' in sampler_raw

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
            "purgeMemoryCaches(includeStaticCaches: true)", "DatabaseManager.purgeSharedMemoryCaches()",
            "sweepStaleTempFiles()", "ViewsMemoryCacheRegistry.shared.purgeAll()",
            "recordRuntimePerfCheckpoint(", "bypassCooldown: true",
        ):
            assert token in mem_body

        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        assert "autoreleasepool" in extract_method_body(app_code, r"\bfunc\s+captureCompositedWindowPNG\b[^{]*\{")


class TestGUIRuntimeObservabilitySmoke:
    def test_gui_app_obs_smoke_writes_session_monotonic_launch_and_termination_flush(
        self, tmp_path: Path
    ) -> None:
        app_bin = BUILD_DIR / "IELTSWorkbench"
        assert app_bin.is_file(), f"IELTSWorkbench binary missing at {app_bin} (run `swift build --package-path app`)"

        db_path = tmp_path / "smoke.db"
        init_db(db_path, timeout=15.0)

        env = os.environ.copy()
        env["IELTS_OBS_SMOKE"] = "1"
        env["IELTS_DB_PATH"] = str(db_path)
        for batch_var in ("IELTS_CAPTURE_DIR", "IELTS_CAPTURE_SCENES"):
            env.pop(batch_var, None)

        proc = subprocess.Popen(
            [str(app_bin)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            stdout, stderr = proc.communicate(timeout=30.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            stdout, stderr = proc.communicate(timeout=5.0)
            raise AssertionError(
                f"IELTSWorkbench IELTS_OBS_SMOKE=1 timed out (>30s).\nstdout={stdout}\nstderr={stderr}"
            )

        assert proc.returncode == 0, f"IELTSWorkbench exited rc={proc.returncode}\nstdout={stdout}\nstderr={stderr}"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            sessions = [dict(r) for r in conn.execute("SELECT * FROM obs_sessions ORDER BY started_at DESC;").fetchall()]
            perf_rows = [dict(r) for r in conn.execute("SELECT * FROM obs_perf_samples ORDER BY id ASC;").fetchall()]
            ui_rows = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]

        assert len(sessions) >= 1, "Expected at least one obs_sessions record from GUI smoke run"
        sess = sessions[0]
        assert sess["session_id"] and sess["started_at"], f"Incomplete obs_sessions start metadata: {sess}"
        assert sess["ended_at"], f"Expected non-empty ended_at after clean GUI termination: {sess}"
        assert sess["schema_version"] == "14.0", f"Expected schema_version == '14.0', got {sess['schema_version']!r}"

        launch_by_metric = {
            r["metric_name"]: r for r in perf_rows if r["sample_kind"] == "launch"
        }
        for required_metric in ("pre_main_ms", "did_finish_launching_ms", "first_frame_ms", "tti_ms"):
            assert required_metric in launch_by_metric, (
                f"Missing launch metric {required_metric!r}; found {sorted(launch_by_metric.keys())}"
            )

        dfl_ms = float(launch_by_metric["did_finish_launching_ms"]["value"])
        ff_ms = float(launch_by_metric["first_frame_ms"]["value"])
        tti_ms = float(launch_by_metric["tti_ms"]["value"])
        assert 0.0 <= dfl_ms <= ff_ms <= tti_ms, (
            f"Launch metrics violated monotonic ordering: did_finish_launching_ms={dfl_ms}, "
            f"first_frame_ms={ff_ms}, tti_ms={tti_ms}"
        )

        pre_main_meta = json.loads(launch_by_metric["pre_main_ms"]["meta_json"] or "{}")
        assert pre_main_meta.get("clock_source") == "wall_clock_proc_starttime", (
            f"Unexpected pre_main_ms meta_json: {pre_main_meta}"
        )

        become_active_ts: list[datetime] = []
        for ev in ui_rows:
            if ev["event_type"] == "window_focus":
                meta = json.loads(ev["meta_json"] or "{}")
                if meta.get("state") == "become_active":
                    become_active_ts.append(datetime.fromisoformat(ev["ts"].replace("Z", "+00:00")))
        become_active_ts.sort()
        for prev_ts, next_ts in zip(become_active_ts, become_active_ts[1:]):
            delta_ms = (next_ts - prev_ts).total_seconds() * 1000.0
            assert delta_ms >= 150.0, (
                f"Detected duplicate become_active events within {delta_ms:.1f}ms (<150ms): {become_active_ts}"
            )

        term_tab_switches = [
            ev for ev in ui_rows
            if ev["event_type"] == "tab_switch" and json.loads(ev["meta_json"] or "{}").get("to") == "app_terminate"
        ]
        assert len(term_tab_switches) >= 1, f"Missing final tab_switch (to == 'app_terminate') in {ui_rows}"
        term_ev = term_tab_switches[-1]
        assert term_ev["duration_ms"] is not None and term_ev["duration_ms"] >= 0
        term_meta = json.loads(term_ev["meta_json"] or "{}")
        assert term_meta.get("from") and term_meta.get("reason") == "app_terminate"
        for redundant_key in ("prev_duration_ms", "dwell_ms", "last_tab"):
            assert redundant_key not in term_meta, f"Redundant key {redundant_key!r} leaked into tab_switch meta: {term_meta}"

        all_metric_names = {r["metric_name"] for r in perf_rows}
        for required_runtime in ("phys_footprint_bytes", "peak_footprint_bytes", "thread_count", "disk_writes_bytes"):
            assert required_runtime in all_metric_names, (
                f"Missing runtime perf metric {required_runtime!r}; found {sorted(all_metric_names)}"
            )
        routine_metrics = {"phys_footprint_bytes", "peak_footprint_bytes", "thread_count", "db_file_bytes", "db_wal_bytes"}
        for r in perf_rows:
            if r["metric_name"] in routine_metrics:
                assert r["meta_json"] is None, f"Routine perf metric {r['metric_name']} should store NULL meta_json, got {r['meta_json']!r}"
        for r in perf_rows:
            if r["meta_json"]:
                assert "checkpoint" not in json.loads(r["meta_json"]), f"Routine checkpoint noise leaked: {r}"


class TestHangObserverDiagnosticsAndExpandedContracts:
    def test_main_thread_hang_observer_static_wiring_and_runtime_detection(self, tmp_path: Path) -> None:
        sampler_path = APP_SOURCES / "Data" / "RuntimePerfSampler.swift"
        _, sampler_code = _read(sampler_path)
        hang_body = extract_class_body(sampler_code, "MainThreadHangObserver")
        for token in (
            "CFRunLoopObserverCreateWithHandler",
            "CFRunLoopAddObserver",
            "CFRunLoopRemoveObserver",
            "ObsPerfMetricName.hangMs",
            "activeUptimeNanoseconds()",
            "NSScrollViewWillStartLiveScrollNotification",
            "NSScrollViewDidEndLiveScrollNotification",
            "recordScrollHitch",
        ):
            assert token in hang_body, f"MainThreadHangObserver missing {token}"
        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        assert not forbidden_timers.search(hang_body), "MainThreadHangObserver must not use polling timers"

        _, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        delegate_body = extract_class_body(app_code, "WorkbenchAppDelegate")
        assert "MainThreadHangObserver(" in delegate_body
        assert "startHangObserverIfNeeded" in delegate_body
        assert "stopHangObserverIfNeeded" in delegate_body
        assert "currentHangContextMeta()" in delegate_body
        assert "stopHangObserverIfNeeded()" in extract_method_body(
            delegate_body, r"\bfunc\s+applicationShouldTerminate\b[^{]*\{"
        )
        assert "stopHangObserverIfNeeded()" in extract_method_body(
            delegate_body, r"\bfunc\s+applicationWillTerminate\b[^{]*\{"
        )

        db_path = tmp_path / "hang_observer.db"
        init_db(db_path, timeout=15.0)
        swift_code = f"""
import CoreFoundation
import Foundation
import IELTSData

@main
struct HangObserverProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-hang-probe", flushBatchSize: 50, flushIntervalSeconds: 60.0
        )
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 20.0, hangThresholdMs: 35.0, hitchCooldownSeconds: 1.0, recorder: recorder
        ) {{
            ["tab": "review", "segment": "listening"]
        }}
        observer.start()
        let mainRL = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {{
            usleep(75_000)
        }}
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.20, false)
        observer.stop()
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "hang_observer_probe",
            swift_code,
            modules=("IELTSData",),
            frameworks=("CoreFoundation",),
            parse_as_library=True,
            run_timeout=20.0,
        )
        assert stdout.strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            rows = [
                dict(r)
                for r in conn.execute(
                    "SELECT sample_kind, metric_name, value, unit, meta_json FROM obs_perf_samples WHERE metric_name = 'hang_ms';"
                ).fetchall()
            ]
        assert len(rows) >= 1, "MainThreadHangObserver failed to record synthetic 75ms main-thread hang"
        sample = rows[0]
        assert sample["sample_kind"] == "fluidity" and sample["unit"] == "ms"
        assert float(sample["value"]) >= 35.0
        meta = json.loads(sample["meta_json"] or "{}")
        assert meta.get("source") == "runloop_observer"
        assert meta.get("tab") == "review" and meta.get("segment") == "listening"

    def test_diagnostics_sheet_view_read_only_contract_and_menu_wiring(self) -> None:
        diag_path = APP_DIR / "DiagnosticsSheetView.swift"
        assert diag_path.is_file(), f"Missing {diag_path}"
        diag_raw, diag_code = _read(diag_path)

        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        assert not forbidden_timers.search(diag_code), "DiagnosticsSheetView must not introduce polling timers"
        assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*ObservabilityRecorder", diag_code)

        for token in (
            "fetchDiagnosticsBundle(topLimit: 8)",
            "runtimeMetrics()",
            "recorder.stats()",
            "recentSpans(limit: 30)",
            "recentDiagnosticErrors(limit: 20)",
            "WindowKeyDownMonitor.stats()",
            "ViewsMemoryCacheRegistry.shared",
            "ObsQueryRuntimeTracker.shared",
            "RuntimePerfSampler.shared.sample",
            "revealDataDirectoryInFinder()",
            "NSPasteboard.general",
        ):
            assert token in diag_code, f"DiagnosticsSheetView missing {token}"
        assert "try? db.fetchSLOReport" not in diag_code
        assert "try? db.fetchObservabilitySummary" not in diag_code
        for label in ('"诊断信息"', '"复制诊断摘要"', '"打开数据目录"', '"概览与 SLO"', '"性能与链路"', '"存储与队列"', '"事件与错误"'):
            assert label in diag_raw, f"DiagnosticsSheetView missing UI label {label}"

        app_raw, app_code = _read(APP_DIR / "IELTSWorkbenchApp.swift")
        assert '"诊断信息…"' in app_raw
        assert "diagnosticsSheetStore.set(true)" in app_code
        assert 'keyboardShortcut("d", modifiers: [.command, .option])' in app_raw

        _, main_code = _read(APP_DIR / "MainWindowView.swift")
        assert "DiagnosticsSheetView(controller: controller)" in main_code

    def test_writing_speaking_and_selection_clip_telemetry_contracts(self) -> None:
        _, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        assert re.search(r"WritingReviewView\([^)]*observabilityRecorder:\s*observabilityRecorder", review_code, re.DOTALL)
        assert re.search(r"SpeakingReviewView\([^)]*observabilityRecorder:\s*observabilityRecorder", review_code, re.DOTALL)

        w_raw, w_code = _read(VIEWS_DIR / "Review" / "WritingReviewView.swift")
        assert re.search(r"observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil", w_code)
        assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", w_code)
        assert ".reviewAction" in w_code
        for token in ('"writing_submission"', '"toggle_prompt"', '"right_tab_switch"'):
            assert token in w_raw, f"WritingReviewView missing telemetry token {token}"
        assert "observabilityRecorder: observabilityRecorder" in w_code

        s_raw, s_code = _read(VIEWS_DIR / "Review" / "SpeakingReviewView.swift")
        assert re.search(r"observabilityRecorder\s*:\s*ObservabilityRecorder\?\s*=\s*nil", s_code)
        assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", s_code)
        assert ".reviewAction" in s_code
        for token in ('"speaking_session"', '"speaking_turn"', '"right_tab_switch"', '"turn_switch"'):
            assert token in s_raw, f"SpeakingReviewView missing telemetry token {token}"
        assert "audioController.configureObservability(" in s_code
        disappear_match = re.search(r"\.onDisappear\s*\{", s_code)
        assert disappear_match is not None
        disappear_body = extract_brace_block(s_code, disappear_match.end() - 1)
        c_idx = disappear_body.find("audioController.cleanup()")
        clr_idx = disappear_body.find("audioController.clearObservabilityCallbacks()")
        assert -1 not in (c_idx, clr_idx) and c_idx < clr_idx

        sa_raw, sa_code = _read(VIEWS_DIR / "Review" / "Components" / "SpeakingAudioPlayerBar.swift")
        for token in (
            "recorder?.recordAudioSpan(span)",
            "type: .uiError",
            "ObsPerfMetricName.audioLoadMs",
            "guard loadMs > 50.0 else { return }",
            "clearObservabilityCallbacks()",
        ):
            assert token in sa_code, f"SpeakingAudioPlayerBar missing {token}"
        assert '"speaking_audio"' in sa_raw

        clip_raw, clip_code = _read(VIEWS_DIR / "Shared" / "SelectionClipHostOverlay.swift")
        assert re.search(r"public\s+weak\s+var\s+observabilityRecorder\s*:\s*ObservabilityRecorder\?", clip_code)
        assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", clip_code)
        assert "type: .clipSave" in clip_code and "type: .uiError" in clip_code and "ObsLog.ui.error" in clip_code
        for key in ('"skill"', '"inserted"', '"has_note"', '"trigger"', '"selection_clip"'):
            assert key in clip_raw, f"SelectionClipHostOverlay missing meta key {key}"

    def test_unified_obs_log_subsystem_and_zero_legacy_oslog_definitions(self) -> None:
        obs_models_path = APP_SOURCES / "Data" / "ObservabilityModels.swift"
        models_raw, _ = _read(obs_models_path)
        assert 'public static let subsystem = "io.github.nanzhi84.IELTSWorkbench"' in models_raw

        legacy_hits: list[str] = []
        direct_logger_hits: list[str] = []
        legacy_pat = re.compile(r"com\.ielts\.workbench|com\.ieltsworkbench\.app")
        direct_logger_pat = re.compile(r"\b(?:Logger|OSLog)\s*\(\s*subsystem\s*:")

        for swift_file in sorted(APP_SOURCES.rglob("*.swift")):
            raw, code = _read(swift_file)
            rel = str(swift_file.relative_to(REPO_ROOT))
            for m in legacy_pat.finditer(raw):
                legacy_hits.append(f"{rel}:{line_number_at(raw, m.start())}")
            if swift_file != obs_models_path:
                for m in direct_logger_pat.finditer(code):
                    direct_logger_hits.append(f"{rel}:{line_number_at(code, m.start())}")

        assert not legacy_hits, f"Found residual legacy OSLog/subsystem strings: {legacy_hits}"
        assert not direct_logger_hits, (
            f"Direct Logger/OSLog(subsystem:) calls outside ObsLog are forbidden: {direct_logger_hits}"
        )

        _, sampler_code = _read(APP_SOURCES / "Data" / "RuntimePerfSampler.swift")
        assert "OSSignposter(subsystem: ObsLog.subsystem" in sampler_code

    def test_dual_threshold_hitch_and_hang_observer_and_fluidity_stats(self, tmp_path: Path) -> None:
        db_path = tmp_path / "hitch_hang_observer.db"
        init_db(db_path, timeout=15.0)
        swift_code = f"""
import CoreFoundation
import Foundation
import IELTSData

@main
struct HitchAndHangProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-hitch-probe", flushBatchSize: 50, flushIntervalSeconds: 60.0
        )
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 25.0, hangThresholdMs: 80.0, hitchCooldownSeconds: 0.0, recorder: recorder
        ) {{
            ["tab": "clips"]
        }}
        observer.start()
        let mainRL = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {{
            usleep(40_000)
        }}
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.12, false)

        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {{
            usleep(100_000)
        }}
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.20, false)
        observer.stop()

        let stats = observer.fluidityStats()
        precondition(stats.hitch_count >= 1, "Expected hitch_count >= 1, got \\(stats.hitch_count)")
        precondition(stats.hang_count >= 1, "Expected hang_count >= 1, got \\(stats.hang_count)")
        precondition(stats.max_turn_ms >= 80.0)
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "hitch_hang_probe",
            swift_code,
            modules=("IELTSData",),
            frameworks=("CoreFoundation",),
            parse_as_library=True,
            run_timeout=20.0,
        )
        assert stdout.strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            metrics = {
                r["metric_name"]: r
                for r in conn.execute(
                    "SELECT sample_kind, metric_name, value, unit, meta_json FROM obs_perf_samples WHERE metric_name IN ('hitch_ms', 'hang_ms');"
                ).fetchall()
            }
        assert "hitch_ms" in metrics and "hang_ms" in metrics
        assert float(metrics["hitch_ms"]["value"]) >= 25.0
        assert float(metrics["hang_ms"]["value"]) >= 80.0
        assert json.loads(metrics["hitch_ms"]["meta_json"])["tab"] == "clips"

    def test_scroll_hitch_emits_scroll_hitch_ms_while_non_scroll_emits_hitch_ms(self, tmp_path: Path) -> None:
        db_path = tmp_path / "scroll_hitch_observer.db"
        init_db(db_path, timeout=15.0)
        swift_code = f"""
import CoreFoundation
import Foundation
import IELTSData

@main
struct ScrollHitchProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-scroll-hitch", flushBatchSize: 50, flushIntervalSeconds: 60.0
        )
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 25.0, hangThresholdMs: 250.0, hitchCooldownSeconds: 0.0, recorder: recorder
        ) {{
            ["tab": "clips"]
        }}
        observer.start()
        let mainRL = CFRunLoopGetMain()
        let center = NotificationCenter.default

        // 1. Hitch during active live-scroll emits scroll_hitch_ms
        center.post(name: Notification.Name("NSScrollViewWillStartLiveScrollNotification"), object: nil)
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {{
            usleep(40_000)
        }}
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.12, false)
        center.post(name: Notification.Name("NSScrollViewDidEndLiveScrollNotification"), object: nil)

        // 2. Hitch outside live-scroll emits hitch_ms
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {{
            usleep(40_000)
        }}
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.12, false)
        observer.stop()

        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "scroll_hitch_probe",
            swift_code,
            modules=("IELTSData",),
            frameworks=("CoreFoundation",),
            parse_as_library=True,
            run_timeout=20.0,
        )
        assert stdout.strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            metrics = {
                r["metric_name"]: r
                for r in conn.execute(
                    "SELECT sample_kind, metric_name, value, unit, meta_json FROM obs_perf_samples WHERE metric_name IN ('scroll_hitch_ms', 'hitch_ms');"
                ).fetchall()
            }
        assert "scroll_hitch_ms" in metrics and "hitch_ms" in metrics
        assert float(metrics["scroll_hitch_ms"]["value"]) >= 25.0
        assert float(metrics["hitch_ms"]["value"]) >= 25.0
        assert json.loads(metrics["scroll_hitch_ms"]["meta_json"])["view"] == "clips"

    def test_data_observability_module_isolation_and_zero_koolearn_leak(self) -> None:
        obs_data_files = (
            APP_SOURCES / "Data" / "ObservabilityModels.swift",
            APP_SOURCES / "Data" / "ObservabilityRecorder.swift",
            APP_SOURCES / "Data" / "RuntimePerfSampler.swift",
            APP_SOURCES / "Data" / "DatabaseManager+Observability.swift",
        )
        forbidden_imports = re.compile(r"\bimport\s+(?:IELTSWeb|IELTSViews|SwiftUI|AppKit|WebKit)\b")
        forbidden_domain = re.compile(r"koolearn|chuguoapi|style_header", re.IGNORECASE)
        for path in obs_data_files:
            raw, code = _read(path)
            assert not forbidden_imports.search(code), f"{path.name} violated Data module isolation"
            assert not forbidden_domain.search(raw), f"{path.name} leaked Koolearn domain/selector"
