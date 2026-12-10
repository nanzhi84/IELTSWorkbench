"""Lightweight verification tests for `scripts/benchmark_perf.py`."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

from conftest import APP_DIR, REPO_ROOT, load_script_module

BENCH_SCRIPT = REPO_ROOT / "scripts" / "benchmark_perf.py"
PROD_DB = REPO_ROOT / "data" / "ielts.db"
bench = load_script_module("benchmark_perf", BENCH_SCRIPT)


class TestPerfBenchmarkHarness:
    def test_darwin_telemetry_samples_current_process(self) -> None:
        telem = bench.DarwinTelemetry()
        if sys.platform != "darwin":
            pytest.skip("Darwin kernel telemetry is macOS-only")
        assert telem.available is True
        sample = telem.sample_pid(os.getpid())
        assert sample is not None
        assert sample.phys_footprint_bytes > 0
        assert sample.peak_footprint_bytes >= sample.phys_footprint_bytes
        assert sample.thread_count >= 1

    def test_scaled_fixture_builder_preserves_prod_db(self, tmp_path: Path) -> None:
        prod_sha_before = hashlib.sha256(PROD_DB.read_bytes()).hexdigest() if PROD_DB.is_file() else None
        counts = bench.build_scaled_benchmark_db(tmp_path / "scaled_1x.db", scale=1)
        assert counts == {
            **counts,
            "practice_logs": 60, "question_items": 2000, "study_clips": 500,
            "writing_submissions": 10, "speaking_sessions": 10, "speaking_turns": 30, "plan_tasks": 8,
        }
        if prod_sha_before is not None:
            assert hashlib.sha256(PROD_DB.read_bytes()).hexdigest() == prod_sha_before

    def test_parsers_dyld_and_sample_output(self) -> None:
        dyld_stderr = """
        Total pre-main time: 184.20 milliseconds (100.0%)
                 dylib loading time: 92.10 milliseconds (50.0%)
                rebase/binding time: 12.40 milliseconds (6.7%)
                    ObjC setup time: 24.30 milliseconds (13.2%)
                   initializer time: 55.40 milliseconds (30.1%)
        """
        parsed_dyld = bench.parse_dyld_statistics(dyld_stderr)
        assert parsed_dyld is not None
        assert parsed_dyld["total_pre_main_ms"] == pytest.approx(184.2, abs=0.05)
        assert parsed_dyld["dylib_loading_ms"] == pytest.approx(92.1, abs=0.05)
        assert parsed_dyld["initializer_ms"] == pytest.approx(55.4, abs=0.05)

        sample_text = """
Call graph:
    2000 Thread_12345   DispatchQueue_1: com.apple.main-thread  (serial)
    + 2000 start  (in dyld) + 2360
    +   1900 NSApplicationMain  (in AppKit)
    +     1900 __CFRunLoopServiceMachPort  (in CoreFoundation)
    +       1900 mach_msg2_trap  (in libsystem_kernel.dylib)
    +   100 ReviewSelectableTextView.decorateAttributedString  (in IELTSViews)
    2000 Thread_67890   DispatchQueue_2: com.apple.root.utility-qos
    + 2000 start_wqthread
        """
        parsed = bench.parse_sample_output(sample_text)
        assert parsed["parsed"] is True and parsed["total_main_samples"] == 2000
        assert parsed["idle_samples"] == 1900 and parsed["active_samples"] == 100
        assert parsed["main_thread_active_pct"] == pytest.approx(5.0, abs=0.01)
        assert parsed["top_active_symbols"][0]["samples"] == 100

        appkit_text = """
Call graph:
    665 Thread_85975174: Main Thread   DispatchQueue_<multiple>
    + 664 start  (in dyld) + 6652
    + !   500 _DPSNextEvent  (in AppKit)
    + !     500 mach_msg2_trap  (in libsystem_kernel.dylib)
    + !   164 ReviewSelectableTextView.makeNSView  (in IELTSViews)
Total number in stack (recursive counted multiple, when >=5):
        """
        parsed_appkit = bench.parse_sample_output(appkit_text)
        assert parsed_appkit["parsed"] is True and parsed_appkit["total_main_samples"] == 665
        assert parsed_appkit["idle_samples"] == 500 and parsed_appkit["active_samples"] == 165
        assert parsed_appkit["top_active_symbols"][0]["samples"] == 164

    def test_compare_speedup_ratios_and_markdown_export(self, tmp_path: Path) -> None:
        base = {
            "metadata": {
                "timestamp_utc": "2026-12-07T00:00:00+00:00", "git_branch": "main",
                "git_commit_short": "base123", "git_dirty": False, "macos_version": "15.0",
                "machine": "arm64", "cpu_brand": "Apple Silicon", "cpu_cores": 12, "memory_gb": 36.0,
                "build_config": "release", "app_kind": "release_bundle", "cli_kind": "release", "thermal_state": "nominal",
            },
            "config": {"mode": "quick", "scale": 1, "iterations": 25},
            "dimensions": {
                "energy_thermal": {
                    "app_nap_ready": True,
                    "app_nap_blocker_count": 0,
                    "repeating_timer_count": 0,
                    "mutation_observer_count": 6,
                },
                "disk_io_footprint": {"main_thread_sync_io_total_hits": 0, "font_resources_size_kb": 665.0},
                "stability": {
                    "sqlite_integrity_ok": True,
                    "sqlite_fk_ok": True,
                    "external_cache_invalidation_ok": True,
                    "prod_db_sha256_untouched": True,
                },
            },
            "metrics": {
                "ui.study_clips_query_cold_us": {
                    "value": 1240.0, "unit": "us", "direction": "lower_is_better", "dimension": "2. UI Resp",
                    "label": "Study Clips Query Cold"
                },
                "ui.writing_inline_diff_hot_us": {
                    "value": 1450.0, "unit": "us", "direction": "lower_is_better", "dimension": "2. UI Resp",
                    "label": "Writing Inline Diff Hot"
                },
                "cpu.concurrent_rw_ops_s": {
                    "value": 10000.0, "unit": "ops/s", "direction": "higher_is_better", "dimension": "4. CPU",
                    "label": "4R+1W Parallel Throughput"
                },
            },
        }
        cand = json.loads(json.dumps(base))
        cand["metadata"]["git_commit_short"] = "opt456"
        cand["metrics"]["ui.study_clips_query_cold_us"]["value"] = 100.0
        cand["metrics"]["ui.writing_inline_diff_hot_us"]["value"] = 10.0
        cand["metrics"]["cpu.concurrent_rw_ops_s"]["value"] = 50000.0

        by_key = {r["key"]: r for r in bench.compute_comparison(base, cand)}
        assert by_key["ui.study_clips_query_cold_us"]["speedup_display"] == "12.4x"
        assert by_key["ui.study_clips_query_cold_us"]["status"] == "IMPROVED"
        assert by_key["ui.writing_inline_diff_hot_us"]["speedup_display"] == "145.0x"
        assert by_key["cpu.concurrent_rw_ops_s"]["speedup_display"] == "5.00x"

        base_p, cand_p, md_p = tmp_path / "base.json", tmp_path / "cand.json", tmp_path / "diff.md"
        base_p.write_text(json.dumps(base), encoding="utf-8")
        cand_p.write_text(json.dumps(cand), encoding="utf-8")

        res = subprocess.run(
            [sys.executable, str(BENCH_SCRIPT), "--compare", str(base_p), "--against", str(cand_p), "--markdown", str(md_p)],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15,
        )
        assert res.returncode == 0, res.stderr
        assert "12.4x" in res.stdout and "145.0x" in res.stdout
        md_text = md_p.read_text(encoding="utf-8")
        assert "**12.4x**" in md_text and "**145.0x**" in md_text

    def test_compare_signed_and_zero_metrics_never_divide_by_zero_or_invert_status(self) -> None:
        specs = (
            ("neg_to_zero_lower", -1.5, 0.0, "MB", "lower_is_better", "REGRESSED", None, "+1.50 MB"),
            ("neg_to_more_neg_lower", -2.0, -5.0, "MB", "lower_is_better", "IMPROVED", None, "-3.00 MB"),
            ("neg_to_less_neg_lower", -2.0, -1.0, "MB", "lower_is_better", "REGRESSED", None, None),
            ("pos_to_neg_lower", 15.8, -0.5, "MB", "lower_is_better", "IMPROVED", None, "-16.30 MB"),
            ("zero_to_neg_higher", 0.0, -3.0, "score", "higher_is_better", "REGRESSED", None, None),
            ("pos_to_zero_higher", 10.0, 0.0, "ops/s", "higher_is_better", "REGRESSED", 0.0, "0.00x"),
        )
        base = {"metrics": {k: {
            "value": b, "unit": u, "direction": d, "dimension": "3. Memory", "label": k
        } for k, b, _, u, d, *_ in specs}}
        cand = {"metrics": {k: {
            "value": c, "unit": u, "direction": d, "dimension": "3. Memory", "label": k
        } for k, _, c, u, d, *_ in specs}}
        rows = {r["key"]: r for r in bench.compute_comparison(base, cand)}
        for k, _, _, _, _, status, ratio, disp in specs:
            assert rows[k]["status"] == status and rows[k]["speedup_ratio"] == ratio
            if disp is not None:
                assert rows[k]["speedup_display"] == disp

    def test_cli_only_benchmark_end_to_end(self, tmp_path: Path) -> None:
        if not any((APP_DIR / ".build" / cfg / "ielts-cli").is_file() for cfg in ("release", "debug")):
            pytest.skip("No built ielts-cli binary available")

        out_json, out_md = tmp_path / "cli_bench.json", tmp_path / "cli_bench.md"
        res = subprocess.run(
            [
                sys.executable, str(BENCH_SCRIPT), "--mode", "cli-only", "--iterations", "10", "--output", str(out_json),
                "--markdown", str(out_md)
            ],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=90,
        )
        assert res.returncode == 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        payload = json.loads(out_json.read_text(encoding="utf-8"))
        for dim in ("launch", "ui_responsiveness", "memory", "cpu_concurrency", "energy_thermal", "disk_io_footprint", "stability"):
            assert dim in payload["dimensions"], f"Missing dimension: {dim}"
        stab = payload["dimensions"]["stability"]
        assert stab["prod_db_sha256_untouched"] is True
        assert stab["sqlite_integrity_ok"] is True
        assert stab["stress_loop_failures"] == 0
        assert payload["metrics"]["launch.cli_cold_invoke_ms"]["value"] > 0
        assert out_md.is_file()
        assert "## 7-Dimension Quantitative Summary" in out_md.read_text(encoding="utf-8")
