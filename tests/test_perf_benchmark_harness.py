"""Lightweight verification tests for `scripts/benchmark_perf.py`.

Validates:
  1. Darwin `proc_pid_rusage` (`RusageInfoV4`) & `proc_pidinfo` (`ProcTaskInfo`) kernel telemetry
     on the live Python process (real non-zero `phys_footprint` & thread count on macOS).
  2. Scaled isolated SQLite fixture builder creates exact expected counts, priority distribution,
     and leaves production `data/ielts.db` SHA-256 completely untouched.
  3. `DYLD_PRINT_STATISTICS` and `/usr/bin/sample` output parsers extract accurate metrics.
  4. `--compare` speedup ratio math (`12.4x`, `145.0x`, regression detection) and Markdown export.
  5. End-to-end `scripts/benchmark_perf.py --mode cli-only` execution producing valid JSON + Markdown
     reports across all 7 dimension keys.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
BENCH_SCRIPT = REPO_ROOT / "scripts" / "benchmark_perf.py"
PROD_DB = REPO_ROOT / "data" / "ielts.db"


def _load_bench_module() -> Any:
    spec = importlib.util.spec_from_file_location("benchmark_perf", str(BENCH_SCRIPT))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["benchmark_perf"] = mod
    spec.loader.exec_module(mod)
    return mod


class TestPerfBenchmarkHarness:
    def test_darwin_telemetry_samples_current_process(self) -> None:
        bench = _load_bench_module()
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
        bench = _load_bench_module()
        prod_sha_before = hashlib.sha256(PROD_DB.read_bytes()).hexdigest() if PROD_DB.is_file() else None

        db_path = tmp_path / "scaled_1x.db"
        counts = bench.build_scaled_benchmark_db(db_path, scale=1)
        assert counts["practice_logs"] == 60
        assert counts["question_items"] == 2000
        assert counts["study_clips"] == 500
        assert counts["writing_submissions"] == 10
        assert counts["speaking_sessions"] == 10
        assert counts["speaking_turns"] == 30
        assert counts["plan_tasks"] == 8

        if prod_sha_before is not None:
            assert hashlib.sha256(PROD_DB.read_bytes()).hexdigest() == prod_sha_before

    def test_parsers_dyld_and_sample_output(self) -> None:
        bench = _load_bench_module()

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
        parsed_sample = bench.parse_sample_output(sample_text)
        assert parsed_sample["parsed"] is True
        assert parsed_sample["total_main_samples"] == 2000
        assert parsed_sample["idle_samples"] == 1900
        assert parsed_sample["active_samples"] == 100
        assert parsed_sample["main_thread_active_pct"] == pytest.approx(5.0, abs=0.01)
        assert parsed_sample["top_active_symbols"][0]["samples"] == 100

        appkit_sample_text = """
Call graph:
    665 Thread_85975174: Main Thread   DispatchQueue_<multiple>
    + 664 start  (in dyld) + 6652
    + !   500 _DPSNextEvent  (in AppKit)
    + !     500 mach_msg2_trap  (in libsystem_kernel.dylib)
    + !   164 ReviewSelectableTextView.makeNSView  (in IELTSViews)
Total number in stack (recursive counted multiple, when >=5):
        """
        parsed_appkit = bench.parse_sample_output(appkit_sample_text)
        assert parsed_appkit["parsed"] is True
        assert parsed_appkit["total_main_samples"] == 665
        assert parsed_appkit["idle_samples"] == 500
        assert parsed_appkit["active_samples"] == 165
        assert parsed_appkit["top_active_symbols"][0]["samples"] == 164

    def test_compare_speedup_ratios_and_markdown_export(self, tmp_path: Path) -> None:
        bench = _load_bench_module()

        base = {
            "metadata": {
                "timestamp_utc": "2026-12-07T00:00:00+00:00",
                "git_branch": "main",
                "git_commit_short": "base123",
                "git_dirty": False,
                "macos_version": "15.0",
                "machine": "arm64",
                "cpu_brand": "Apple Silicon",
                "cpu_cores": 12,
                "memory_gb": 36.0,
                "build_config": "release",
                "app_kind": "release_bundle",
                "cli_kind": "release",
                "thermal_state": "nominal",
            },
            "config": {"mode": "quick", "scale": 1, "iterations": 25},
            "dimensions": {
                "energy_thermal": {
                    "app_nap_ready": True,
                    "app_nap_blocker_count": 0,
                    "repeating_timer_count": 0,
                    "mutation_observer_count": 6,
                },
                "disk_io_footprint": {
                    "main_thread_sync_io_total_hits": 0,
                    "font_resources_size_kb": 665.0,
                },
                "stability": {
                    "sqlite_integrity_ok": True,
                    "sqlite_fk_ok": True,
                    "external_cache_invalidation_ok": True,
                    "prod_db_sha256_untouched": True,
                },
            },
            "metrics": {
                "ui.study_clips_query_cold_us": {
                    "value": 1240.0,
                    "unit": "us",
                    "direction": "lower_is_better",
                    "dimension": "2. UI Resp",
                    "label": "Study Clips Query Cold",
                },
                "ui.writing_inline_diff_hot_us": {
                    "value": 1450.0,
                    "unit": "us",
                    "direction": "lower_is_better",
                    "dimension": "2. UI Resp",
                    "label": "Writing Inline Diff Hot",
                },
                "cpu.concurrent_rw_ops_s": {
                    "value": 10000.0,
                    "unit": "ops/s",
                    "direction": "higher_is_better",
                    "dimension": "4. CPU",
                    "label": "4R+1W Parallel Throughput",
                },
            },
        }
        cand = json.loads(json.dumps(base))
        cand["metadata"]["git_commit_short"] = "opt456"
        cand["metrics"]["ui.study_clips_query_cold_us"]["value"] = 100.0  # 12.4x speedup
        cand["metrics"]["ui.writing_inline_diff_hot_us"]["value"] = 10.0  # 145.0x speedup
        cand["metrics"]["cpu.concurrent_rw_ops_s"]["value"] = 50000.0  # 5.00x speedup

        rows = bench.compute_comparison(base, cand)
        by_key = {r["key"]: r for r in rows}
        assert by_key["ui.study_clips_query_cold_us"]["speedup_display"] == "12.4x"
        assert by_key["ui.study_clips_query_cold_us"]["status"] == "IMPROVED"
        assert by_key["ui.writing_inline_diff_hot_us"]["speedup_display"] == "145.0x"
        assert by_key["cpu.concurrent_rw_ops_s"]["speedup_display"] == "5.00x"

        base_p = tmp_path / "base.json"
        cand_p = tmp_path / "cand.json"
        md_p = tmp_path / "diff.md"
        base_p.write_text(json.dumps(base), encoding="utf-8")
        cand_p.write_text(json.dumps(cand), encoding="utf-8")

        res = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--compare",
                str(base_p),
                "--against",
                str(cand_p),
                "--markdown",
                str(md_p),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res.returncode == 0, res.stderr
        assert "12.4x" in res.stdout
        assert "145.0x" in res.stdout
        md_text = md_p.read_text(encoding="utf-8")
        assert "**12.4x**" in md_text
        assert "**145.0x**" in md_text

    def test_compare_signed_and_zero_metrics_never_divide_by_zero_or_invert_status(self) -> None:
        bench = _load_bench_module()

        def _mk(metrics: dict[str, tuple[float, str, str]]) -> dict[str, Any]:
            return {
                "metrics": {
                    k: {
                        "value": v,
                        "unit": unit,
                        "direction": direction,
                        "dimension": "3. Memory",
                        "label": k,
                    }
                    for k, (v, unit, direction) in metrics.items()
                }
            }

        base = _mk(
            {
                "neg_to_zero_lower": (-1.5, "MB", "lower_is_better"),
                "neg_to_more_neg_lower": (-2.0, "MB", "lower_is_better"),
                "neg_to_less_neg_lower": (-2.0, "MB", "lower_is_better"),
                "pos_to_neg_lower": (15.8, "MB", "lower_is_better"),
                "zero_to_neg_higher": (0.0, "score", "higher_is_better"),
                "pos_to_zero_higher": (10.0, "ops/s", "higher_is_better"),
            }
        )
        cand = _mk(
            {
                "neg_to_zero_lower": (0.0, "MB", "lower_is_better"),
                "neg_to_more_neg_lower": (-5.0, "MB", "lower_is_better"),
                "neg_to_less_neg_lower": (-1.0, "MB", "lower_is_better"),
                "pos_to_neg_lower": (-0.5, "MB", "lower_is_better"),
                "zero_to_neg_higher": (-3.0, "score", "higher_is_better"),
                "pos_to_zero_higher": (0.0, "ops/s", "higher_is_better"),
            }
        )

        rows = {r["key"]: r for r in bench.compute_comparison(base, cand)}

        assert rows["neg_to_zero_lower"]["status"] == "REGRESSED"
        assert rows["neg_to_zero_lower"]["speedup_ratio"] is None
        assert rows["neg_to_zero_lower"]["speedup_display"] == "+1.50 MB"

        assert rows["neg_to_more_neg_lower"]["status"] == "IMPROVED"
        assert rows["neg_to_more_neg_lower"]["speedup_ratio"] is None
        assert rows["neg_to_more_neg_lower"]["speedup_display"] == "-3.00 MB"

        assert rows["neg_to_less_neg_lower"]["status"] == "REGRESSED"
        assert rows["neg_to_less_neg_lower"]["speedup_ratio"] is None

        assert rows["pos_to_neg_lower"]["status"] == "IMPROVED"
        assert rows["pos_to_neg_lower"]["speedup_ratio"] is None
        assert rows["pos_to_neg_lower"]["speedup_display"] == "-16.30 MB"

        assert rows["zero_to_neg_higher"]["status"] == "REGRESSED"
        assert rows["zero_to_neg_higher"]["speedup_ratio"] is None

        assert rows["pos_to_zero_higher"]["status"] == "REGRESSED"
        assert rows["pos_to_zero_higher"]["speedup_ratio"] == 0.0
        assert rows["pos_to_zero_higher"]["speedup_display"] == "0.00x"

    def test_cli_only_benchmark_end_to_end(self, tmp_path: Path) -> None:
        cli_candidates = [
            REPO_ROOT / "app" / ".build" / "release" / "ielts-cli",
            REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli",
        ]
        if not any(c.is_file() for c in cli_candidates):
            pytest.skip("No built ielts-cli binary available")

        out_json = tmp_path / "cli_bench.json"
        out_md = tmp_path / "cli_bench.md"
        res = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--mode",
                "cli-only",
                "--iterations",
                "10",
                "--output",
                str(out_json),
                "--markdown",
                str(out_md),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=90,
        )
        assert res.returncode == 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        payload = json.loads(out_json.read_text(encoding="utf-8"))
        for dim in (
            "launch",
            "ui_responsiveness",
            "memory",
            "cpu_concurrency",
            "energy_thermal",
            "disk_io_footprint",
            "stability",
        ):
            assert dim in payload["dimensions"], f"Missing dimension: {dim}"
        assert payload["dimensions"]["stability"]["prod_db_sha256_untouched"] is True
        assert payload["dimensions"]["stability"]["sqlite_integrity_ok"] is True
        assert payload["dimensions"]["stability"]["stress_loop_failures"] == 0
        assert payload["metrics"]["launch.cli_cold_invoke_ms"]["value"] > 0
        assert out_md.is_file() and "## 7-Dimension Quantitative Summary" in out_md.read_text(encoding="utf-8")
