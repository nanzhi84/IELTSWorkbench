from __future__ import annotations

import hashlib
import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest

from conftest import APP_DIR, REPO_ROOT, init_db, open_conn

BENCH_SCRIPT = REPO_ROOT / "scripts" / "benchmark_perf.py"
CAPTURE_UI_SCRIPT = REPO_ROOT / "scripts" / "capture_ui_screenshots.py"
PROD_DB = REPO_ROOT / "data" / "ielts.db"


class TestPerfBenchmarkHarness:
    def test_cli_help_and_stale_bundle_freshness_gate(self, tmp_path: Path) -> None:
        help_res = subprocess.run(
            [sys.executable, str(BENCH_SCRIPT), "--help"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert help_res.returncode == 0, help_res.stderr
        for flag in (
            "--mode",
            "--seed-obs",
            "--allow-stale",
            "--compare",
            "--fail-on-regression",
            "--compare-live-obs",
        ):
            assert flag in help_res.stdout

        cli_candidates = [APP_DIR / ".build" / cfg / "ielts-cli" for cfg in ("release", "debug")]
        cli_bin = next((p for p in cli_candidates if p.is_file()), None)
        if cli_bin is None:
            pytest.skip("No built ielts-cli binary available")

        stale_bundle = tmp_path / "StaleBench.app"
        exe = stale_bundle / "Contents" / "MacOS" / "IELTSWorkbench"
        exe.parent.mkdir(parents=True)
        exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        os.chmod(exe, 0o755)
        (stale_bundle / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"IELTSGitSHA": "000000000000"}))

        res_stale = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--mode",
                "quick",
                "--binary",
                str(stale_bundle),
                "--cli-binary",
                str(cli_bin),
                "--output",
                str(tmp_path / "stale.json"),
                "--markdown",
                str(tmp_path / "stale.md"),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res_stale.returncode == 2, (
            f"Expected exit 2 on stale app bundle, got {res_stale.returncode}\n{res_stale.stderr}"
        )
        assert "--allow-stale" in res_stale.stderr

    def test_compare_speedup_ratios_and_markdown_export(self, tmp_path: Path) -> None:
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
        cand["metrics"]["ui.study_clips_query_cold_us"]["value"] = 100.0
        cand["metrics"]["ui.writing_inline_diff_hot_us"]["value"] = 10.0
        cand["metrics"]["cpu.concurrent_rw_ops_s"]["value"] = 50000.0

        base_p, cand_p = tmp_path / "base.json", tmp_path / "cand.json"
        json_p, md_p = tmp_path / "diff.json", tmp_path / "diff.md"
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
                "--json-out",
                str(json_p),
                "--markdown",
                str(md_p),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res.returncode == 0, res.stderr
        diff_payload = json.loads(json_p.read_text(encoding="utf-8"))
        by_key = {r["key"]: r for r in diff_payload["comparison"]}
        assert by_key["ui.study_clips_query_cold_us"]["speedup_display"] == "12.4x"
        assert by_key["ui.study_clips_query_cold_us"]["status"] == "IMPROVED"
        assert by_key["ui.writing_inline_diff_hot_us"]["speedup_display"] == "145.0x"
        assert by_key["cpu.concurrent_rw_ops_s"]["speedup_display"] == "5.00x"
        assert "12.4x" in res.stdout and "145.0x" in res.stdout
        md_text = md_p.read_text(encoding="utf-8")
        assert "**12.4x**" in md_text and "**145.0x**" in md_text

    def test_compare_signed_and_zero_metrics_never_divide_by_zero_or_invert_status(self, tmp_path: Path) -> None:
        specs = (
            ("neg_to_zero_lower", -1.5, 0.0, "MB", "lower_is_better", "REGRESSED", None, "+1.50 MB"),
            ("neg_to_more_neg_lower", -2.0, -5.0, "MB", "lower_is_better", "IMPROVED", None, "-3.00 MB"),
            ("neg_to_less_neg_lower", -2.0, -1.0, "MB", "lower_is_better", "REGRESSED", None, None),
            ("pos_to_neg_lower", 15.8, -0.5, "MB", "lower_is_better", "IMPROVED", None, "-16.30 MB"),
            ("zero_to_neg_higher", 0.0, -3.0, "score", "higher_is_better", "REGRESSED", None, None),
            ("pos_to_zero_higher", 10.0, 0.0, "ops/s", "higher_is_better", "REGRESSED", 0.0, "0.00x"),
        )
        base = {
            "metadata": {
                "git_commit_short": "base000",
                "build_config": "release",
                "git_branch": "main",
                "git_dirty": False,
            },
            "config": {"mode": "quick", "scale": 1, "iterations": 10},
            "dimensions": {
                "energy_thermal": {
                    "app_nap_ready": True,
                    "app_nap_blocker_count": 0,
                    "repeating_timer_count": 0,
                    "mutation_observer_count": 0,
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
                k: {"value": b, "unit": u, "direction": d, "dimension": "3. Memory", "label": k}
                for k, b, _, u, d, *_ in specs
            },
        }
        cand = {
            "metadata": {
                "git_commit_short": "cand111",
                "build_config": "release",
                "git_branch": "main",
                "git_dirty": False,
            },
            "config": {"mode": "quick", "scale": 1, "iterations": 10},
            "dimensions": base["dimensions"],
            "metrics": {
                k: {"value": c, "unit": u, "direction": d, "dimension": "3. Memory", "label": k}
                for k, _, c, u, d, *_ in specs
            },
        }
        base_p, cand_p, out_p = (
            tmp_path / "signed_base.json",
            tmp_path / "signed_cand.json",
            tmp_path / "signed_out.json",
        )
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
                "--json-out",
                str(out_p),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res.returncode == 0, res.stderr
        rows = {r["key"]: r for r in json.loads(out_p.read_text(encoding="utf-8"))["comparison"]}
        for k, _, _, _, _, status, ratio, disp in specs:
            assert rows[k]["status"] == status and rows[k]["speedup_ratio"] == ratio
            if disp is not None:
                assert rows[k]["speedup_display"] == disp

    def test_cli_only_benchmark_end_to_end_with_obs_seeding_and_darwin_telemetry(self, tmp_path: Path) -> None:
        if not any((APP_DIR / ".build" / cfg / "ielts-cli").is_file() for cfg in ("release", "debug")):
            pytest.skip("No built ielts-cli binary available")

        prod_sha_before = hashlib.sha256(PROD_DB.read_bytes()).hexdigest() if PROD_DB.is_file() else None
        out_json, out_md = tmp_path / "cli_bench.json", tmp_path / "cli_bench.md"
        res = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--mode",
                "cli-only",
                "--scale",
                "1",
                "--seed-obs",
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
        if prod_sha_before is not None:
            assert hashlib.sha256(PROD_DB.read_bytes()).hexdigest() == prod_sha_before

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
        if sys.platform == "darwin":
            assert payload["config"]["darwin_telemetry_available"] is True

        counts = payload["config"]["fixture_counts"]
        assert counts["practice_logs"] == 40
        assert counts["question_items"] == 2000
        assert counts["study_clips"] == 500
        assert counts["writing_submissions"] == 10
        assert counts["speaking_sessions"] == 10
        assert counts["speaking_turns"] == 30
        assert counts["obs_sessions"] >= 4
        assert counts["obs_ui_events"] == 120
        assert counts["obs_audio_play_spans"] == 40
        assert counts["obs_capture_runs"] == 30
        assert counts["obs_perf_samples"] == 160

        stab = payload["dimensions"]["stability"]
        assert stab["prod_db_sha256_untouched"] is True
        assert stab["sqlite_integrity_ok"] is True
        assert stab["sqlite_fk_ok"] is True
        assert stab["stress_loop_failures"] == 0
        assert payload["metrics"]["launch.cli_cold_invoke_ms"]["value"] > 0
        assert payload["metrics"]["ui.obs_slo_ms"]["value"] >= 0
        assert payload["metrics"]["ui.obs_summary_ms"]["value"] >= 0
        assert payload["metrics"]["ui.obs_prune_ms"]["value"] >= 0
        assert isinstance(payload.get("git_commit"), str) and len(payload["git_commit"]) > 0
        assert "git_branch" in payload and "git_dirty" in payload
        assert out_md.is_file()
        md_text = out_md.read_text(encoding="utf-8")
        assert "## 7-Dimension Quantitative Summary" in md_text
        assert payload["git_commit"][:7] in md_text

    def test_fail_on_regression_gate_ignore_patterns_and_git_commit_metadata(self, tmp_path: Path) -> None:
        base = {
            "metadata": {
                "timestamp_utc": "2026-12-10T00:00:00+00:00",
                "git_branch": "main",
                "git_commit": "aaaaaaa111111111111111111111111111111111",
                "git_commit_short": "aaaaaaa",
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
                    "value": 100.0,
                    "unit": "us",
                    "direction": "lower_is_better",
                    "dimension": "2. UI Resp",
                    "label": "Study Clips Query Cold",
                },
                "cpu.concurrent_rw_ops_s": {
                    "value": 20000.0,
                    "unit": "ops/s",
                    "direction": "higher_is_better",
                    "dimension": "4. CPU",
                    "label": "4R+1W Parallel Throughput",
                },
            },
        }
        cand = json.loads(json.dumps(base))
        cand["metadata"]["git_commit"] = "bbbbbbb222222222222222222222222222222222"
        cand["metadata"]["git_commit_short"] = "bbbbbbb"
        cand["metrics"]["ui.study_clips_query_cold_us"]["value"] = 250.0
        cand["metrics"]["cpu.concurrent_rw_ops_s"]["value"] = 21000.0

        base_p, cand_p = tmp_path / "base.json", tmp_path / "cand.json"
        base_p.write_text(json.dumps(base), encoding="utf-8")
        cand_p.write_text(json.dumps(cand), encoding="utf-8")

        out_fail_json, out_fail_md = tmp_path / "fail.json", tmp_path / "fail.md"
        res_fail = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--compare",
                str(base_p),
                "--against",
                str(cand_p),
                "--fail-on-regression",
                "--json-out",
                str(out_fail_json),
                "--md-out",
                str(out_fail_md),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res_fail.returncode == 2, (
            f"Expected exit code 2 on regression, got {res_fail.returncode}\n{res_fail.stderr}"
        )
        fail_payload = json.loads(out_fail_json.read_text(encoding="utf-8"))
        assert fail_payload["git_commit"] == "bbbbbbb222222222222222222222222222222222"
        assert fail_payload["regression_gate"]["passed"] is False
        assert "ui.study_clips_query_cold_us" in fail_payload["regression_gate"]["blocking_regressions"]
        assert "bbbbbbb" in out_fail_md.read_text(encoding="utf-8")

        out_ign_json, out_ign_md = tmp_path / "ignored.json", tmp_path / "ignored.md"
        res_ign = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--compare",
                str(base_p),
                "--against",
                str(cand_p),
                "--fail-on-regression",
                "--regression-ignore",
                "ui.study_clips_*",
                "--json-out",
                str(out_ign_json),
                "--md-out",
                str(out_ign_md),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res_ign.returncode == 0, (
            f"Expected exit code 0 when regressed metric ignored, got {res_ign.returncode}\n{res_ign.stderr}"
        )
        ign_payload = json.loads(out_ign_json.read_text(encoding="utf-8"))
        assert ign_payload["regression_gate"]["passed"] is True
        assert "ui.study_clips_query_cold_us" in ign_payload["regression_gate"]["ignored_regressions"]

    def test_compare_live_obs_is_strictly_read_only_with_zero_sha256_mutation(self, tmp_path: Path) -> None:
        live_db = tmp_path / "live_obs.db"
        init_db(live_db, timeout=15.0)
        with open_conn(live_db) as conn:
            conn.executemany(
                """
                INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit)
                VALUES (?, ?, ?, ?, ?, ?);
                """,
                [
                    ("sess-live-1", "2026-12-10T01:00:00.000Z", "launch", "tti_ms", 210.0, "ms"),
                    (
                        "sess-live-1",
                        "2026-12-10T01:00:01.000Z",
                        "memory",
                        "phys_footprint_bytes",
                        96 * 1024 * 1024,
                        "bytes",
                    ),
                    ("sess-live-2", "2026-12-10T02:00:00.000Z", "launch", "tti_ms", 260.0, "ms"),
                    ("sess-live-2", "2026-12-10T02:00:01.000Z", "fluidity", "hang_ms", 290.0, "ms"),
                ],
            )
            conn.commit()

        sha_before = hashlib.sha256(live_db.read_bytes()).hexdigest()
        wal_path = Path(f"{live_db}-wal")
        wal_sha_before = hashlib.sha256(wal_path.read_bytes()).hexdigest() if wal_path.is_file() else None

        stub_report = {
            "metadata": {
                "timestamp_utc": "2026-12-10T00:00:00+00:00",
                "git_branch": "main",
                "git_commit": "ccccccc333333333333333333333333333333333",
                "git_commit_short": "ccccccc",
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
            "config": {"mode": "cli-only", "scale": 1, "iterations": 10},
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
                "launch.gui_cold_tti_ms": {
                    "value": 180.0,
                    "unit": "ms",
                    "direction": "lower_is_better",
                    "dimension": "1. Launch",
                    "label": "GUI Cold TTI",
                },
            },
        }
        base_p, cand_p = tmp_path / "live_base.json", tmp_path / "live_cand.json"
        base_p.write_text(json.dumps(stub_report), encoding="utf-8")
        cand_p.write_text(json.dumps(stub_report), encoding="utf-8")
        out_json, out_md = tmp_path / "live_cmp.json", tmp_path / "live_cmp.md"

        res = subprocess.run(
            [
                sys.executable,
                str(BENCH_SCRIPT),
                "--compare",
                str(base_p),
                "--against",
                str(cand_p),
                "--compare-live-obs",
                str(live_db),
                "--json-out",
                str(out_json),
                "--md-out",
                str(out_md),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res.returncode == 0, f"compare-live-obs failed:\nstdout={res.stdout}\nstderr={res.stderr}"
        assert hashlib.sha256(live_db.read_bytes()).hexdigest() == sha_before
        assert (hashlib.sha256(wal_path.read_bytes()).hexdigest() if wal_path.is_file() else None) == wal_sha_before

        payload = json.loads(out_json.read_text(encoding="utf-8"))
        live_comp = payload["live_observability_comparison"]
        assert live_comp["db_sha256_untouched"] is True
        assert live_comp["wal_sha256_untouched"] is True
        assert live_comp["total_samples"] == 4
        assert live_comp["session_count"] == 2
        assert len(live_comp["comparison_rows"]) >= 2
        assert "mode=ro" in live_comp["read_only_uri"]

    def test_capture_ui_screenshots_batch_mode_rejects_live_only_scene_with_exit_code_2(self) -> None:
        for live_only_scene in ("practice", "clip-popover", "capture-sheet"):
            res = subprocess.run(
                [sys.executable, str(CAPTURE_UI_SCRIPT), "--mode", "batch", "--scenes", live_only_scene],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert res.returncode == 2, (
                f"Expected exit code 2 for --mode batch --scenes {live_only_scene}, got {res.returncode}\n"
                f"stdout={res.stdout}\nstderr={res.stderr}"
            )
            assert "--mode live" in res.stderr and "--mode batch" in res.stderr
