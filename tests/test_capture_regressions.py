"""End-to-end capture regression tests (JS bridge -> Swift parser -> SQLite).

Runs the real `KoolearnCaptureBridge.js` under a deterministic virtual-clock Node.js
harness and feeds captured/static payloads through the real compiled Swift
`KoolearnCaptureParser`, `CaptureQualityAuditor`, and isolated temporary SQLite
`DatabaseManager` instances initialized from `scripts/init_db.py`.

Strictly offline: zero network calls, zero background AI/CLI calls, and zero
mutation of production `data/ielts.db`.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_ROOT / "tests" / "fixtures" / "capture_regression"
CASES_DIR = FIXTURE_DIR / "cases"
BRIDGE_HARNESS_JS = FIXTURE_DIR / "bridge_harness.js"
SWIFT_LAYER2_SRC = FIXTURE_DIR / "swift_layer2_runner.swift"
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
DEFAULT_BUILD_DIR = REPO_ROOT / "app" / ".build" / "debug"
PROD_DB = REPO_ROOT / "data" / "ielts.db"


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _local_ymd_from_ms(epoch_ms: int) -> str:
    return datetime.fromtimestamp(epoch_ms / 1000.0).strftime("%Y-%m-%d")


def _resolve_placeholders(text: str, start_ms: int) -> str:
    if "{local_ymd}" in text:
        return text.replace("{local_ymd}", _local_ymd_from_ms(start_ms))
    return text


def _load_cases(case_ids: list[str] | None = None) -> list[dict[str, Any]]:
    id_filter = set(case_ids) if case_ids else None
    cases: list[dict[str, Any]] = []
    for path in sorted(CASES_DIR.glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        if id_filter is not None and data.get("id") not in id_filter:
            continue
        cases.append(data)
    cases.sort(key=lambda c: (str(c.get("category", "")), str(c.get("id", ""))))
    return cases


def _ensure_swift_layer2_binary(build_dir: Path = DEFAULT_BUILD_DIR) -> Path:
    web_mod = build_dir / "IELTSWeb.swiftmodule"
    data_mod = build_dir / "IELTSData.swiftmodule"
    web_lib = build_dir / "libIELTSWeb.a"
    data_lib = build_dir / "libIELTSData.a"

    missing = [p for p in (web_mod, data_mod, web_lib, data_lib) if not p.exists()]
    if missing:
        missing_str = ", ".join(str(p) for p in missing)
        raise RuntimeError(
            f"Missing compiled Swift artifacts ({missing_str}). "
            "Run `swift build --package-path app` first."
        )

    hasher = hashlib.sha256()
    hasher.update(SWIFT_LAYER2_SRC.read_bytes())
    for artifact in (web_lib, data_lib):
        st = artifact.stat()
        hasher.update(f"{artifact.name}:{st.st_size}:{st.st_mtime_ns}".encode("utf-8"))
    cache_key = hasher.hexdigest()[:16]

    cache_dir = Path(tempfile.gettempdir()) / "ielts-capture-regression-cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    exe_path = cache_dir / f"swift_layer2_runner_{cache_key}"
    if exe_path.exists() and os.access(exe_path, os.X_OK):
        return exe_path

    tmp_exe = cache_dir / f".swift_layer2_runner_{cache_key}.{os.getpid()}"
    cmd = [
        "swiftc",
        "-parse-as-library",
        "-I",
        str(build_dir),
        "-L",
        str(build_dir),
        "-lIELTSWeb",
        "-lIELTSData",
        "-lsqlite3",
        "-framework",
        "WebKit",
        "-framework",
        "AppKit",
        "-framework",
        "AVFoundation",
        str(SWIFT_LAYER2_SRC),
        "-o",
        str(tmp_exe),
    ]
    res = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=90)
    if res.returncode != 0:
        tmp_exe.unlink(missing_ok=True)
        raise RuntimeError(
            f"Failed to compile Swift Layer 2 runner (rc={res.returncode}):\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    os.replace(tmp_exe, exe_path)
    return exe_path


def _run_layer1(node_bin: str, case: dict[str, Any], bridge_js: Path = BRIDGE_JS) -> dict[str, Any]:
    layer1 = case.get("layer1")
    if not layer1:
        return {"skipped": True}
    payload = dict(layer1)
    payload["bridgePath"] = str(bridge_js)
    res = subprocess.run(
        [node_bin, str(BRIDGE_HARNESS_JS)],
        input=json.dumps(payload, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=25,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"Layer 1 JS harness failed for '{case['id']}' (rc={res.returncode}):\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return json.loads(res.stdout)


def _init_template_db(template_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(template_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=20,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"init_db.py failed (rc={res.returncode}):\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )


def _run_layer2_batch(
    swift_bin: Path,
    db_dir: Path,
    tasks: list[dict[str, Any]],
) -> dict[str, dict[str, Any]]:
    if not tasks:
        return {}
    res = subprocess.run(
        [str(swift_bin)],
        input=json.dumps({"db_dir": str(db_dir), "tasks": tasks}, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=60,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"Layer 2 Swift runner failed (rc={res.returncode}):\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    parsed = json.loads(res.stdout)
    return {item["task_id"]: item for item in parsed.get("results", [])}


def _extract_js_tier(record: dict[str, Any]) -> int:
    msg = record.get("message")
    if not isinstance(msg, dict):
        return 0
    for container in (msg, msg.get("payload")):
        if isinstance(container, dict):
            tel = container.get("bridge_telemetry")
            if isinstance(tel, dict) and isinstance(tel.get("completeness_tier"), int):
                return int(tel["completeness_tier"])
    return 0


def _extract_js_fp(record: dict[str, Any]) -> str:
    msg = record.get("message")
    if not isinstance(msg, dict):
        return ""
    for container in (msg, msg.get("payload")):
        if isinstance(container, dict):
            fp = container.get("source_fingerprint")
            if isinstance(fp, str) and fp:
                return fp
    return ""


def _extract_js_trigger(record: dict[str, Any]) -> str:
    msg = record.get("message")
    if isinstance(msg, dict) and isinstance(msg.get("bridge_telemetry"), dict):
        return str(msg["bridge_telemetry"].get("trigger_source") or "")
    return ""


def _extract_js_retries(record: dict[str, Any]) -> int:
    msg = record.get("message")
    if isinstance(msg, dict) and isinstance(msg.get("bridge_telemetry"), dict):
        return int(msg["bridge_telemetry"].get("js_retries") or 0)
    return 0


def _evaluate_case(
    case: dict[str, Any],
    l1_out: dict[str, Any],
    l2_results: list[dict[str, Any]],
) -> list[str]:
    expectations = case.get("expectations") or {}
    l1_exp = expectations.get("layer1") or {}
    l2_exp = expectations.get("layer2") or {}
    start_ms = int((case.get("layer1") or {}).get("startMs") or 1796700000000)
    failures: list[str] = []

    if case.get("layer1") is not None:
        captures = l1_out.get("autoCaptureCaptures") or []
        fail_msgs = l1_out.get("autoCaptureFailures") or []
        uncaught = l1_out.get("uncaughtErrors") or []
        intervals = l1_out.get("intervalDelays") or []
        checkpoints = l1_out.get("checkpoints") or {}
        host_syncs = l1_out.get("hostSyncEvents") or []

        capture_count = len(captures)
        failure_count = len(fail_msgs)
        tiers = [_extract_js_tier(c) for c in captures]
        fps = [_extract_js_fp(c) for c in captures]
        triggers = [_extract_js_trigger(c) for c in captures]
        retries_list = [_extract_js_retries(c) for c in captures]
        fail_reasons = [
            str((m.get("message") or {}).get("reason") or "")
            for m in fail_msgs
            if isinstance(m.get("message"), dict)
        ]

        if "capture_count" in l1_exp and capture_count != int(l1_exp["capture_count"]):
            failures.append(f"layer1.capture_count: expected {l1_exp['capture_count']}, got {capture_count}")
        if "min_capture_count" in l1_exp and capture_count < int(l1_exp["min_capture_count"]):
            failures.append(f"layer1.min_capture_count: expected >= {l1_exp['min_capture_count']}, got {capture_count}")
        if "max_capture_count" in l1_exp and capture_count > int(l1_exp["max_capture_count"]):
            failures.append(f"layer1.max_capture_count: expected <= {l1_exp['max_capture_count']}, got {capture_count}")

        if "failure_count" in l1_exp and failure_count != int(l1_exp["failure_count"]):
            failures.append(
                f"layer1.failure_count: expected {l1_exp['failure_count']}, got {failure_count} (reasons={fail_reasons})"
            )
        if l1_exp.get("expected_failure_reasons"):
            allowed = set(l1_exp["expected_failure_reasons"])
            if not any(r in allowed for r in fail_reasons):
                failures.append(f"layer1.expected_failure_reasons: expected one of {sorted(allowed)}, got {fail_reasons}")
        if "expected_failure_retries" in l1_exp and fail_msgs:
            actual_retries = int((fail_msgs[0].get("message") or {}).get("retries") or 0)
            if actual_retries != int(l1_exp["expected_failure_retries"]):
                failures.append(
                    f"layer1.expected_failure_retries: expected {l1_exp['expected_failure_retries']}, got {actual_retries}"
                )
        if "max_failure_at_ms" in l1_exp and fail_msgs:
            first_fail_ms = int(fail_msgs[0].get("atMs") or 0)
            if first_fail_ms > int(l1_exp["max_failure_at_ms"]):
                failures.append(
                    f"layer1.max_failure_at_ms: expected <= {l1_exp['max_failure_at_ms']}ms, got {first_fail_ms}ms"
                )

        if "min_completeness_tier" in l1_exp:
            final_tier = tiers[-1] if tiers else 0
            if final_tier < int(l1_exp["min_completeness_tier"]):
                failures.append(
                    f"layer1.min_completeness_tier: expected >= {l1_exp['min_completeness_tier']}, got {final_tier} (all={tiers})"
                )

        if l1_exp.get("require_sync_route_from_host"):
            if not l1_out.get("hasSyncRouteFromHost"):
                failures.append("layer1.require_sync_route_from_host: bridge.syncRouteFromHost missing")
            elif not any(ev.get("available") and ev.get("returnValue") is True for ev in host_syncs):
                failures.append(
                    f"layer1.require_sync_route_from_host: syncRouteFromHost never returned true (events={host_syncs})"
                )

        if l1_exp.get("require_zero_uncaught_errors", True) and uncaught:
            failures.append(f"layer1.uncaught_errors: got {len(uncaught)} uncaught JS error(s): {uncaught[:2]}")
        if l1_exp.get("require_zero_intervals", False) and intervals:
            failures.append(f"layer1.zero_intervals: expected 0 setInterval calls, got {len(intervals)}")
        if "max_active_timers_at_end" in l1_exp:
            active_timers = int(l1_out.get("activeTimers") or 0)
            if active_timers > int(l1_exp["max_active_timers_at_end"]):
                failures.append(
                    f"layer1.max_active_timers_at_end: expected <= {l1_exp['max_active_timers_at_end']}, got {active_timers}"
                )
        if "min_js_errors" in l1_exp:
            fail_diag_errs = max(
                [int(((m.get("message") or {}).get("diagnostics") or {}).get("js_errors") or 0) for m in fail_msgs]
                + [int((l1_out.get("finalDiagnostics") or {}).get("js_errors") or 0)]
            )
            if fail_diag_errs < int(l1_exp["min_js_errors"]):
                failures.append(f"layer1.min_js_errors: expected >= {l1_exp['min_js_errors']}, got {fail_diag_errs}")

        if l1_exp.get("expected_fingerprints"):
            expected_fps = [_resolve_placeholders(fp, start_ms) for fp in l1_exp["expected_fingerprints"]]
            if l1_exp.get("require_all_captures_same_fingerprint"):
                if not fps or set(fps) != {expected_fps[0]}:
                    failures.append(f"layer1.expected_fingerprints: expected all == {expected_fps[0]}, got {fps}")
            elif len(expected_fps) == 1 and len(fps) >= 1 and "min_capture_count" in l1_exp:
                if fps[-1] != expected_fps[0]:
                    failures.append(f"layer1.expected_fingerprints: expected last == {expected_fps[0]}, got {fps}")
            elif fps != expected_fps:
                failures.append(f"layer1.expected_fingerprints: expected {expected_fps}, got {fps}")

        if l1_exp.get("expected_fingerprint_prefixes"):
            prefixes = list(l1_exp["expected_fingerprint_prefixes"])
            if not fps or not all(any(fp.startswith(pre) for pre in prefixes) for fp in fps):
                failures.append(f"layer1.expected_fingerprint_prefixes: expected {prefixes}, got {fps}")

        if l1_exp.get("require_manual_capture_matches_last_fp"):
            manual_caps = l1_out.get("captures") or {}
            if not manual_caps or not fps:
                failures.append("layer1.require_manual_capture_matches_last_fp: missing manual or auto capture")
            else:
                last_manual = list(manual_caps.values())[-1]
                manual_fp = str((last_manual or {}).get("source_fingerprint") or "")
                if manual_fp != fps[-1]:
                    failures.append(
                        f"layer1.require_manual_capture_matches_last_fp: manual {manual_fp!r} != auto {fps[-1]!r}"
                    )

        for expected_trig in l1_exp.get("expected_trigger_sources_contain") or []:
            if expected_trig not in triggers:
                failures.append(f"layer1.expected_trigger_sources_contain: missing {expected_trig!r} in {triggers}")

        if "min_dispatched_js_retries" in l1_exp:
            max_retries = max(retries_list) if retries_list else 0
            if max_retries < int(l1_exp["min_dispatched_js_retries"]):
                failures.append(
                    f"layer1.min_dispatched_js_retries: expected >= {l1_exp['min_dispatched_js_retries']}, got {max_retries}"
                )

        if l1_exp.get("require_evicted_result_api_or_pinned_rescue"):
            if not captures:
                failures.append("layer1.pinned_rescue: no capture dispatched")
            else:
                payload = (captures[-1].get("message") or {}).get("payload") or {}
                pinned = payload.get("pinned_cache") or []
                if not any("getquestiondata" in str(e.get("url", "")).lower() for e in pinned):
                    failures.append(f"layer1.pinned_rescue: getQuestionData missing from pinned_cache (len={len(pinned)})")

        for cp_name, cp_exp in (l1_exp.get("checkpoints") or {}).items():
            actual_cp = checkpoints.get(cp_name)
            if actual_cp is None:
                failures.append(f"layer1.checkpoint.{cp_name}: missing checkpoint")
                continue
            for field, exp_val in cp_exp.items():
                if actual_cp.get(field) != exp_val:
                    failures.append(f"layer1.checkpoint.{cp_name}.{field}: expected {exp_val}, got {actual_cp.get(field)}")

    if l2_exp:
        if "task_count" in l2_exp and len(l2_results) != int(l2_exp["task_count"]):
            failures.append(f"layer2.task_count: expected {l2_exp['task_count']}, got {len(l2_results)}")

        allowed_anomaly_codes = set(l2_exp.get("allowed_anomaly_codes") or [])
        for idx, res in enumerate(l2_results):
            if l2_exp.get("expected_draft_kind") and res.get("draft_kind") != l2_exp["expected_draft_kind"]:
                failures.append(
                    f"layer2.task[{idx}].draft_kind: expected {l2_exp['expected_draft_kind']!r}, got {res.get('draft_kind')!r}"
                )
            if l2_exp.get("require_zero_error_code", False) and res.get("error_code") is not None:
                failures.append(
                    f"layer2.task[{idx}].error_code: expected nil, got {res.get('error_code')!r} ({res.get('error_detail')})"
                )
            audit = res.get("audit") or {}
            unexpected_anomalies = [a for a in (audit.get("anomalies") or []) if a.get("code") not in allowed_anomaly_codes]
            if "max_audit_anomalies" in l2_exp and len(unexpected_anomalies) > int(l2_exp["max_audit_anomalies"]):
                codes = [a.get("code") for a in unexpected_anomalies]
                failures.append(
                    f"layer2.task[{idx}].audit_anomalies: expected <= {l2_exp['max_audit_anomalies']}, got {len(unexpected_anomalies)} ({codes})"
                )
            if l2_exp.get("require_zero_richness_regression", True) and audit.get("has_regression"):
                failures.append(f"layer2.task[{idx}].richness_regression: detected richness regression")
            db_sum = res.get("db_summary") or {}
            if l2_exp.get("require_db_integrity", True):
                if db_sum.get("db_error"):
                    failures.append(f"layer2.task[{idx}].db_error: {db_sum['db_error']}")
                if not db_sum.get("integrity_ok"):
                    failures.append(f"layer2.task[{idx}].db_integrity: PRAGMA integrity_check failed")
                if not db_sum.get("foreign_keys_ok"):
                    failures.append(f"layer2.task[{idx}].db_foreign_keys: PRAGMA foreign_key_check failed")

        if l2_exp.get("require_richness_upgrade") and len(l2_results) >= 2:
            first_score = int((l2_results[0].get("audit") or {}).get("richness_score") or 0)
            last_score = int((l2_results[-1].get("audit") or {}).get("richness_score") or 0)
            if last_score <= first_score:
                failures.append(f"layer2.require_richness_upgrade: expected {last_score} > {first_score}")

        if l2_exp.get("final_db") and l2_results:
            final_db = l2_results[-1].get("db_summary") or {}
            for field, exp_val in l2_exp["final_db"].items():
                if final_db.get(field) != exp_val:
                    failures.append(f"layer2.final_db.{field}: expected {exp_val}, got {final_db.get(field)}")

        for check in l2_exp.get("per_task_checks") or []:
            t_idx = int(check["index"])
            if t_idx >= len(l2_results):
                failures.append(f"layer2.per_task[{t_idx}]: missing task result (only {len(l2_results)} task(s))")
                continue
            res = l2_results[t_idx]
            prefix = f"layer2.task[{t_idx}]"

            if "draft_kind" in check and res.get("draft_kind") != check["draft_kind"]:
                failures.append(f"{prefix}.draft_kind: expected {check['draft_kind']!r}, got {res.get('draft_kind')!r}")
            if "expected_error_code" in check and res.get("error_code") != check["expected_error_code"]:
                failures.append(
                    f"{prefix}.error_code: expected {check['expected_error_code']!r}, got {res.get('error_code')!r}"
                )
            if check.get("required_diagnostics"):
                actual_codes = {d.get("code") for d in (res.get("diagnostics") or [])}
                for req_code in check["required_diagnostics"]:
                    if req_code not in actual_codes:
                        failures.append(f"{prefix}.diagnostics: missing {req_code!r} in {sorted(actual_codes)}")

            obj = res.get("objective")
            if obj is not None:
                for key in ("skill", "test_name", "distinct_parts"):
                    if key in check and obj.get(key) != check[key]:
                        failures.append(f"{prefix}.{key}: expected {check[key]!r}, got {obj.get(key)!r}")
                for key in ("question_count", "raw_score"):
                    if key in check and obj.get(key) != int(check[key]):
                        failures.append(f"{prefix}.{key}: expected {check[key]}, got {obj.get(key)}")
                if "q_nums_range" in check:
                    lo, hi = check["q_nums_range"]
                    expected_nums = list(range(int(lo), int(hi) + 1))
                    if obj.get("q_nums") != expected_nums:
                        failures.append(f"{prefix}.q_nums: expected {lo}..{hi}, got {obj.get('q_nums')}")
                if check.get("required_question_types"):
                    actual_qt = set(obj.get("question_types") or [])
                    for qt in check["required_question_types"]:
                        if qt not in actual_qt:
                            failures.append(f"{prefix}.question_types: missing {qt!r} in {sorted(actual_qt)}")
                mats = obj.get("materials") or []
                if "min_material_count" in check and len(mats) < int(check["min_material_count"]):
                    failures.append(f"{prefix}.material_count: expected >= {check['min_material_count']}, got {len(mats)}")
                total_blocks = sum(int(m.get("content_block_count") or 0) for m in mats)
                total_groups = sum(int(m.get("question_group_count") or 0) for m in mats)
                if "min_content_blocks" in check and total_blocks < int(check["min_content_blocks"]):
                    failures.append(f"{prefix}.content_blocks: expected >= {check['min_content_blocks']}, got {total_blocks}")
                if "min_question_groups" in check and total_groups < int(check["min_question_groups"]):
                    failures.append(f"{prefix}.question_groups: expected >= {check['min_question_groups']}, got {total_groups}")
                if "min_explanations" in check and int(obj.get("explanation_count") or 0) < int(check["min_explanations"]):
                    failures.append(f"{prefix}.explanations: expected >= {check['min_explanations']}, got {obj.get('explanation_count')}")
                if "material_title_contains" in check:
                    needle = str(check["material_title_contains"]).lower()
                    titles = [str(m.get("title") or "") for m in mats]
                    if not any(needle in t.lower() for t in titles):
                        failures.append(f"{prefix}.material_title: expected {needle!r} in {titles}")
                audio_urls = [str(m.get("audio_url") or "") for m in mats if m.get("audio_url")]
                if "min_audio_url_count" in check and len(audio_urls) < int(check["min_audio_url_count"]):
                    failures.append(f"{prefix}.audio_url_count: expected >= {check['min_audio_url_count']}, got {len(audio_urls)}")
                if "required_audio_url_substring" in check:
                    needle = str(check["required_audio_url_substring"])
                    if not any(needle in u for u in audio_urls):
                        failures.append(f"{prefix}.audio_url: missing {needle!r} in {audio_urls}")
                all_imgs = [u for m in mats for u in (m.get("image_urls") or [])]
                if "required_image_url_substring" in check:
                    needle = str(check["required_image_url_substring"])
                    if not any(needle in u for u in all_imgs):
                        failures.append(f"{prefix}.image_urls: missing {needle!r} in {all_imgs}")
                if "forbidden_image_url_substring" in check:
                    needle = str(check["forbidden_image_url_substring"])
                    if any(needle in u for u in all_imgs):
                        failures.append(f"{prefix}.image_urls: forbidden noise {needle!r} found in {all_imgs}")

            wr = res.get("writing")
            if wr is not None:
                for key in ("task_type", "test_name"):
                    if key in check and wr.get(key) != check[key]:
                        failures.append(f"{prefix}.{key}: expected {check[key]!r}, got {wr.get(key)!r}")
                if "min_paragraphs" in check and int(wr.get("paragraph_count") or 0) < int(check["min_paragraphs"]):
                    failures.append(f"{prefix}.paragraphs: expected >= {check['min_paragraphs']}, got {wr.get('paragraph_count')}")
                if "min_word_count" in check and int(wr.get("word_count") or 0) < int(check["min_word_count"]):
                    failures.append(f"{prefix}.word_count: expected >= {check['min_word_count']}, got {wr.get('word_count')}")
                if "essay_contains" in check and str(check["essay_contains"]) not in str(wr.get("essay_text") or ""):
                    failures.append(f"{prefix}.essay_contains: missing expected excerpt")
                wr_imgs = ([wr["image_url"]] if wr.get("image_url") else []) + list(wr.get("extra_image_urls") or [])
                if "expected_image_count" in check and len(wr_imgs) != int(check["expected_image_count"]):
                    failures.append(f"{prefix}.image_count: expected {check['expected_image_count']}, got {len(wr_imgs)} ({wr_imgs})")
                if "required_image_url_substring" in check and str(check["required_image_url_substring"]) not in str(wr.get("image_url") or ""):
                    failures.append(f"{prefix}.image_url: missing {check['required_image_url_substring']!r}")
                if "required_extra_image_substring" in check:
                    needle = str(check["required_extra_image_substring"])
                    if not any(needle in u for u in (wr.get("extra_image_urls") or [])):
                        failures.append(f"{prefix}.extra_image_urls: missing {needle!r}")
                if "forbidden_image_url_substring" in check:
                    needle = str(check["forbidden_image_url_substring"])
                    if any(needle in u for u in wr_imgs):
                        failures.append(f"{prefix}.image_urls: forbidden noise {needle!r} found in {wr_imgs}")

            sp = res.get("speaking")
            if sp is not None:
                if "question_count" in check and int(sp.get("question_count") or 0) != int(check["question_count"]):
                    failures.append(f"{prefix}.speaking.question_count: expected {check['question_count']}, got {sp.get('question_count')}")
                if "recorded_count" in check and int(sp.get("recorded_question_count") or 0) != int(check["recorded_count"]):
                    failures.append(f"{prefix}.speaking.recorded_count: expected {check['recorded_count']}, got {sp.get('recorded_question_count')}")
                if "prompt_audio_count" in check and int(sp.get("prompt_audio_count") or 0) != int(check["prompt_audio_count"]):
                    failures.append(f"{prefix}.speaking.prompt_audio_count: expected {check['prompt_audio_count']}, got {sp.get('prompt_audio_count')}")
                user_audios = [str(q.get("user_audio_url") or "") for q in (sp.get("questions") or [])]
                for req_sub in check.get("required_user_audio_substrings") or []:
                    if not any(req_sub in u for u in user_audios):
                        failures.append(f"{prefix}.speaking.user_audio: missing {req_sub!r} in {user_audios}")
                for bad_sub in check.get("forbidden_user_audio_substrings") or []:
                    if any(bad_sub in u for u in user_audios):
                        failures.append(f"{prefix}.speaking.user_audio: stale/bleed audio {bad_sub!r} found in {user_audios}")

        for bleed in l2_exp.get("bleed_checks") or []:
            t_idx = int(bleed["task_index"])
            if t_idx >= len(l2_results):
                continue
            res = l2_results[t_idx]
            obj = res.get("objective")
            sp = res.get("speaking")
            haystack_parts: list[str] = []
            if obj:
                haystack_parts.append(str(obj.get("test_name") or ""))
                haystack_parts.extend(str(m.get("title") or "") for m in (obj.get("materials") or []))
                actual_q_nums = set(obj.get("q_nums") or [])
                for bad_q in bleed.get("forbidden_q_nums") or []:
                    if int(bad_q) in actual_q_nums:
                        failures.append(f"bleed.task[{t_idx}]: forbidden q_num {bad_q} leaked into task")
            if sp:
                haystack_parts.append(str(sp.get("topic_title") or ""))
                actual_keys = {str(q.get("source_question_key") or "") for q in (sp.get("questions") or [])}
                for bad_key in bleed.get("forbidden_question_keys") or []:
                    if bad_key in actual_keys:
                        failures.append(f"bleed.task[{t_idx}]: forbidden speaking key {bad_key!r} leaked into task")
            haystack = " ".join(haystack_parts).lower()
            for bad_title in bleed.get("forbidden_titles") or []:
                if str(bad_title).lower() in haystack:
                    failures.append(f"bleed.task[{t_idx}]: forbidden title token {bad_title!r} leaked into {haystack!r}")

    return failures


def _execute_cases(
    case_ids: list[str] | None = None,
    bridge_js: Path = BRIDGE_JS,
) -> dict[str, list[str]]:
    node_bin = shutil.which("node")
    assert node_bin, "`node` executable is required on PATH"

    cases = _load_cases(case_ids=case_ids)
    assert cases, "No capture regression cases found"

    needs_layer2 = any((c.get("layer2") or {}).get("source", "none") != "none" for c in cases)
    swift_bin = _ensure_swift_layer2_binary() if needs_layer2 else None

    l1_outputs: dict[str, dict[str, Any]] = {}
    layer2_tasks: list[dict[str, Any]] = []
    case_task_ids: dict[str, list[str]] = {}

    for case in cases:
        cid = str(case["id"])
        l1_out = _run_layer1(node_bin, case, bridge_js=bridge_js)
        l1_outputs[cid] = l1_out

        l2_cfg = case.get("layer2") or {"source": "none"}
        src_mode = l2_cfg.get("source", "none")
        persist = bool(l2_cfg.get("persist", True))
        check_local_media = bool(l2_cfg.get("check_local_media_cache", False))
        db_name = f"{cid}.db"
        tids: list[str] = []

        if src_mode == "layer1_captures":
            for idx, rec in enumerate(l1_out.get("autoCaptureCaptures") or []):
                tid = f"{cid}::cap_{idx}"
                tids.append(tid)
                layer2_tasks.append({
                    "task_id": tid,
                    "db_name": db_name,
                    "payload_json": json.dumps(rec.get("message"), ensure_ascii=False),
                    "persist": persist,
                    "check_local_media_cache": check_local_media,
                })
        elif src_mode == "layer1_last_capture":
            captures = l1_out.get("autoCaptureCaptures") or []
            if captures:
                tid = f"{cid}::last"
                tids.append(tid)
                layer2_tasks.append({
                    "task_id": tid,
                    "db_name": db_name,
                    "payload_json": json.dumps(captures[-1].get("message"), ensure_ascii=False),
                    "persist": persist,
                    "check_local_media_cache": check_local_media,
                })
        elif src_mode == "static_payloads":
            for idx, raw_payload in enumerate(l2_cfg.get("payloads") or []):
                tid = f"{cid}::static_{idx}"
                tids.append(tid)
                payload_str = (
                    raw_payload if isinstance(raw_payload, str) else json.dumps(raw_payload, ensure_ascii=False)
                )
                layer2_tasks.append({
                    "task_id": tid,
                    "db_name": db_name,
                    "payload_json": payload_str,
                    "persist": persist,
                    "check_local_media_cache": check_local_media,
                })

        case_task_ids[cid] = tids

    l2_by_task: dict[str, dict[str, Any]] = {}
    if layer2_tasks:
        assert swift_bin is not None
        with tempfile.TemporaryDirectory(prefix="ielts-capture-reg-db-") as tmpdir:
            db_dir = Path(tmpdir)
            template_db = db_dir / "_template.db"
            _init_template_db(template_db)
            seen_dbs: set[str] = set()
            for task in layer2_tasks:
                db_name = task["db_name"]
                if db_name not in seen_dbs:
                    shutil.copy2(template_db, db_dir / db_name)
                    seen_dbs.add(db_name)
            l2_by_task = _run_layer2_batch(swift_bin, db_dir, layer2_tasks)

    return {
        str(case["id"]): _evaluate_case(
            case,
            l1_outputs[str(case["id"])],
            [l2_by_task[tid] for tid in case_task_ids.get(str(case["id"]), []) if tid in l2_by_task],
        )
        for case in cases
    }


ALL_CASE_IDS = [str(case["id"]) for case in _load_cases()]


@pytest.fixture(scope="module")
def capture_regression_results() -> dict[str, list[str]]:
    db_hash_before = _sha256(PROD_DB) if PROD_DB.exists() else None
    results = _execute_cases()
    if db_hash_before is not None:
        assert _sha256(PROD_DB) == db_hash_before, "Capture regression tests must never mutate data/ielts.db"
    return results


class TestCaptureRegressions:
    @pytest.mark.parametrize("case_id", ALL_CASE_IDS)
    def test_capture_regression_case(
        self,
        case_id: str,
        capture_regression_results: dict[str, list[str]],
    ) -> None:
        failures = capture_regression_results[case_id]
        assert not failures, f"Capture regression '{case_id}' failed:\n  - " + "\n  - ".join(failures)


class TestCaptureRegressionGuards:
    def test_p3_host_kvo_fallback_regression_is_detected(self, tmp_path: Path) -> None:
        """Removing syncRouteFromHost must cause the C16 T2 Reading P3 incident regression test to fail."""
        original_js = BRIDGE_JS.read_text(encoding="utf-8")
        assert "syncRouteFromHost," in original_js or "syncRouteFromHost:" in original_js
        sabotaged_path = tmp_path / "sabotaged_bridge_no_kvo.js"
        sabotaged_path.write_text(re.sub(r"\bsyncRouteFromHost\b\s*,", "", original_js), encoding="utf-8")

        failures = _execute_cases(case_ids=["c16_t2_r_p3_host_kvo_fallback"], bridge_js=sabotaged_path)[
            "c16_t2_r_p3_host_kvo_fallback"
        ]
        assert failures, "Expected c16_t2_r_p3_host_kvo_fallback to fail when syncRouteFromHost is removed"

    def test_p2_end_cached_reuse_regression_is_detected(self, tmp_path: Path) -> None:
        """Breaking isExactResultIdMatchedEntry must cause the C16 T2 Reading P2 incident test to fail."""
        original_js = BRIDGE_JS.read_text(encoding="utf-8")
        marker = "function isExactResultIdMatchedEntry("
        assert marker in original_js
        idx = original_js.index(marker)
        brace_idx = original_js.index("{", idx)
        sabotaged_js = original_js[: brace_idx + 1] + " return false; " + original_js[brace_idx + 1 :]
        sabotaged_path = tmp_path / "sabotaged_bridge_no_end_reuse.js"
        sabotaged_path.write_text(sabotaged_js, encoding="utf-8")

        failures = _execute_cases(case_ids=["c16_t2_r_p2_end_cached_reuse"], bridge_js=sabotaged_path)[
            "c16_t2_r_p2_end_cached_reuse"
        ]
        assert failures, "Expected c16_t2_r_p2_end_cached_reuse to fail when exact resultId cache reuse is disabled"

    def test_regression_harnesses_remain_offline_and_local_only(self) -> None:
        for path in (BRIDGE_HARNESS_JS, SWIFT_LAYER2_SRC):
            src = path.read_text(encoding="utf-8")
            for forbidden in (
                r"\bagy\s+-p\b",
                r"api\.openai\.com",
                r"api\.anthropic\.com",
                r"generativelanguage\.googleapis\.com",
                r"urllib\.request",
                r"\bimport\s+requests\b",
                r"URLSession\.shared",
            ):
                assert not re.search(forbidden, src), f"Forbidden network/AI pattern {forbidden!r} in {path}"
