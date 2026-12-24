from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any

import pytest

from conftest import BRIDGE_HARNESS_JS, BRIDGE_JS, BUILD_DIR, FIXTURES_DIR, REPO_ROOT, init_db, run_bridge_harness

FIXTURE_DIR = FIXTURES_DIR / "capture_regression"
CASES_DIR = FIXTURE_DIR / "cases"
SWIFT_LAYER2_SRC = FIXTURE_DIR / "swift_layer2_runner.swift"
PROD_DB = REPO_ROOT / "data" / "ielts.db"


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _resolve_placeholders(text: str, start_ms: int) -> str:
    if "{local_ymd}" in text:
        return text.replace("{local_ymd}", datetime.fromtimestamp(start_ms / 1000.0).strftime("%Y-%m-%d"))
    return text


def _load_cases(case_ids: list[str] | None = None) -> list[dict[str, Any]]:
    id_filter = set(case_ids) if case_ids else None
    cases = [
        data
        for path in sorted(CASES_DIR.glob("*.json"))
        if (data := json.loads(path.read_text(encoding="utf-8"))) and (id_filter is None or data.get("id") in id_filter)
    ]
    cases.sort(key=lambda c: (str(c.get("category", "")), str(c.get("id", ""))))
    return cases


def _ensure_swift_layer2_binary(build_dir: Path = BUILD_DIR) -> Path:
    artifacts = [
        build_dir / f for f in ("IELTSWeb.swiftmodule", "IELTSData.swiftmodule", "libIELTSWeb.a", "libIELTSData.a")
    ]
    missing = [str(p) for p in artifacts if not p.exists()]
    if missing:
        raise RuntimeError(
            f"Missing compiled Swift artifacts ({', '.join(missing)}). Run `swift build --package-path app` first."
        )

    hasher = hashlib.sha256(SWIFT_LAYER2_SRC.read_bytes())
    for lib in artifacts[2:]:
        st = lib.stat()
        hasher.update(f"{lib.name}:{st.st_size}:{st.st_mtime_ns}".encode("utf-8"))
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
        raise RuntimeError(f"Failed to compile Swift Layer 2 runner (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")
    os.replace(tmp_exe, exe_path)
    return exe_path


def _run_layer2_batch(swift_bin: Path, db_dir: Path, tasks: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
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
        raise RuntimeError(f"Layer 2 Swift runner failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")
    return {item["task_id"]: item for item in json.loads(res.stdout).get("results", [])}


def _js_telemetry(record: dict[str, Any]) -> dict[str, Any]:
    msg = record.get("message")
    if isinstance(msg, dict):
        for container in (msg, msg.get("payload")):
            if isinstance(container, dict) and isinstance(container.get("bridge_telemetry"), dict):
                return container["bridge_telemetry"]
    return {}


def _js_fp(record: dict[str, Any]) -> str:
    msg = record.get("message")
    if isinstance(msg, dict):
        for container in (msg, msg.get("payload")):
            if (
                isinstance(container, dict)
                and isinstance(container.get("source_fingerprint"), str)
                and container["source_fingerprint"]
            ):
                return container["source_fingerprint"]
    return ""


def _evaluate_case(case: dict[str, Any], l1_out: dict[str, Any], l2_results: list[dict[str, Any]]) -> list[str]:
    expectations = case.get("expectations") or {}
    l1_exp = expectations.get("layer1") or {}
    l2_exp = expectations.get("layer2") or {}
    start_ms = int((case.get("layer1") or {}).get("startMs") or 1796700000000)
    failures: list[str] = []

    def chk_eq(label: str, actual: Any, expected: Any, note: str = "") -> None:
        if actual != expected:
            failures.append(f"{label}: expected {expected!r}, got {actual!r}{note}")

    def chk_min(label: str, actual: int, minimum: int, note: str = "") -> None:
        if actual < minimum:
            failures.append(f"{label}: expected >= {minimum}, got {actual}{note}")

    def chk_max(label: str, actual: int, maximum: int, note: str = "") -> None:
        if actual > maximum:
            failures.append(f"{label}: expected <= {maximum}, got {actual}{note}")

    if case.get("layer1") is not None:
        captures = l1_out.get("autoCaptureCaptures") or []
        fail_msgs = l1_out.get("autoCaptureFailures") or []
        uncaught = l1_out.get("uncaughtErrors") or []
        intervals = l1_out.get("intervalDelays") or []
        checkpoints = l1_out.get("checkpoints") or {}
        host_syncs = l1_out.get("hostSyncEvents") or []

        tiers = [int(_js_telemetry(c).get("completeness_tier") or 0) for c in captures]
        fps = [_js_fp(c) for c in captures]
        triggers = [str(_js_telemetry(c).get("trigger_source") or "") for c in captures]
        retries_list = [int(_js_telemetry(c).get("js_retries") or 0) for c in captures]
        fail_reasons = [
            str((m.get("message") or {}).get("reason") or "") for m in fail_msgs if isinstance(m.get("message"), dict)
        ]

        if "capture_count" in l1_exp:
            chk_eq("layer1.capture_count", len(captures), int(l1_exp["capture_count"]))
        if "min_capture_count" in l1_exp:
            chk_min("layer1.min_capture_count", len(captures), int(l1_exp["min_capture_count"]))
        if "max_capture_count" in l1_exp:
            chk_max("layer1.max_capture_count", len(captures), int(l1_exp["max_capture_count"]))
        if "failure_count" in l1_exp:
            chk_eq("layer1.failure_count", len(fail_msgs), int(l1_exp["failure_count"]), f" (reasons={fail_reasons})")
        if l1_exp.get("expected_failure_reasons"):
            allowed = set(l1_exp["expected_failure_reasons"])
            if not any(r in allowed for r in fail_reasons):
                failures.append(
                    f"layer1.expected_failure_reasons: expected one of {sorted(allowed)}, got {fail_reasons}"
                )
        if "expected_failure_retries" in l1_exp and fail_msgs:
            chk_eq(
                "layer1.expected_failure_retries",
                int((fail_msgs[0].get("message") or {}).get("retries") or 0),
                int(l1_exp["expected_failure_retries"]),
            )
        if "max_failure_at_ms" in l1_exp and fail_msgs:
            chk_max("layer1.max_failure_at_ms", int(fail_msgs[0].get("atMs") or 0), int(l1_exp["max_failure_at_ms"]))
        if "min_completeness_tier" in l1_exp:
            chk_min(
                "layer1.min_completeness_tier",
                tiers[-1] if tiers else 0,
                int(l1_exp["min_completeness_tier"]),
                f" (all={tiers})",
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
            chk_max(
                "layer1.max_active_timers_at_end",
                int(l1_out.get("activeTimers") or 0),
                int(l1_exp["max_active_timers_at_end"]),
            )
        if "min_js_errors" in l1_exp:
            fail_diag_errs = max(
                [int(((m.get("message") or {}).get("diagnostics") or {}).get("js_errors") or 0) for m in fail_msgs]
                + [int((l1_out.get("finalDiagnostics") or {}).get("js_errors") or 0)]
            )
            chk_min("layer1.min_js_errors", fail_diag_errs, int(l1_exp["min_js_errors"]))
        if l1_exp.get("expected_fingerprints"):
            expected_fps = [_resolve_placeholders(fp, start_ms) for fp in l1_exp["expected_fingerprints"]]
            if l1_exp.get("require_all_captures_same_fingerprint"):
                if not fps or set(fps) != {expected_fps[0]}:
                    failures.append(f"layer1.expected_fingerprints: expected all == {expected_fps[0]}, got {fps}")
            elif len(expected_fps) == 1 and len(fps) >= 1 and "min_capture_count" in l1_exp:
                chk_eq("layer1.expected_fingerprints", fps[-1], expected_fps[0])
            else:
                chk_eq("layer1.expected_fingerprints", fps, expected_fps)
        if l1_exp.get("expected_fingerprint_prefixes"):
            prefixes = list(l1_exp["expected_fingerprint_prefixes"])
            if not fps or not all(any(fp.startswith(pre) for pre in prefixes) for fp in fps):
                failures.append(f"layer1.expected_fingerprint_prefixes: expected {prefixes}, got {fps}")
        if l1_exp.get("require_manual_capture_matches_last_fp"):
            manual_caps = l1_out.get("captures") or {}
            if not manual_caps or not fps:
                failures.append("layer1.require_manual_capture_matches_last_fp: missing manual or auto capture")
            else:
                chk_eq(
                    "layer1.require_manual_capture_matches_last_fp",
                    str((list(manual_caps.values())[-1] or {}).get("source_fingerprint") or ""),
                    fps[-1],
                )
        for expected_trig in l1_exp.get("expected_trigger_sources_contain") or []:
            if expected_trig not in triggers:
                failures.append(f"layer1.expected_trigger_sources_contain: missing {expected_trig!r} in {triggers}")
        if "min_dispatched_js_retries" in l1_exp:
            chk_min(
                "layer1.min_dispatched_js_retries",
                max(retries_list, default=0),
                int(l1_exp["min_dispatched_js_retries"]),
            )
        if l1_exp.get("require_evicted_result_api_or_pinned_rescue"):
            pinned = (
                (((captures[-1].get("message") or {}).get("payload") or {}).get("pinned_cache") or [])
                if captures
                else []
            )
            if not captures or not any("getquestiondata" in str(e.get("url", "")).lower() for e in pinned):
                failures.append(
                    "layer1.pinned_rescue: getQuestionData missing from pinned_cache "
                    f"(captures={len(captures)}, len={len(pinned)})"
                )
        for cp_name, cp_exp in (l1_exp.get("checkpoints") or {}).items():
            actual_cp = checkpoints.get(cp_name)
            if actual_cp is None:
                failures.append(f"layer1.checkpoint.{cp_name}: missing checkpoint")
            else:
                for field, exp_val in cp_exp.items():
                    chk_eq(f"layer1.checkpoint.{cp_name}.{field}", actual_cp.get(field), exp_val)

    if l2_exp:
        if "task_count" in l2_exp:
            chk_eq("layer2.task_count", len(l2_results), int(l2_exp["task_count"]))
        allowed_anomaly_codes = set(l2_exp.get("allowed_anomaly_codes") or [])
        for idx, res in enumerate(l2_results):
            if l2_exp.get("expected_draft_kind"):
                chk_eq(f"layer2.task[{idx}].draft_kind", res.get("draft_kind"), l2_exp["expected_draft_kind"])
            if l2_exp.get("require_zero_error_code", False) and res.get("error_code") is not None:
                failures.append(
                    f"layer2.task[{idx}].error_code: expected nil, got {res.get('error_code')!r} ({res.get('error_detail')})"
                )
            audit = res.get("audit") or {}
            unexpected = [a for a in (audit.get("anomalies") or []) if a.get("code") not in allowed_anomaly_codes]
            if "max_audit_anomalies" in l2_exp:
                chk_max(
                    f"layer2.task[{idx}].audit_anomalies",
                    len(unexpected),
                    int(l2_exp["max_audit_anomalies"]),
                    f" ({[a.get('code') for a in unexpected]})",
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
            first_s = int((l2_results[0].get("audit") or {}).get("richness_score") or 0)
            last_s = int((l2_results[-1].get("audit") or {}).get("richness_score") or 0)
            if last_s <= first_s:
                failures.append(f"layer2.require_richness_upgrade: expected {last_s} > {first_s}")

        if l2_exp.get("final_db") and l2_results:
            final_db = l2_results[-1].get("db_summary") or {}
            for field, exp_val in l2_exp["final_db"].items():
                chk_eq(f"layer2.final_db.{field}", final_db.get(field), exp_val)

        for check in l2_exp.get("per_task_checks") or []:
            t_idx = int(check["index"])
            if t_idx >= len(l2_results):
                failures.append(f"layer2.per_task[{t_idx}]: missing task result (only {len(l2_results)} task(s))")
                continue
            res = l2_results[t_idx]
            prefix = f"layer2.task[{t_idx}]"
            if "draft_kind" in check:
                chk_eq(f"{prefix}.draft_kind", res.get("draft_kind"), check["draft_kind"])
            if "expected_error_code" in check:
                chk_eq(f"{prefix}.error_code", res.get("error_code"), check["expected_error_code"])
            actual_diag = {d.get("code") for d in (res.get("diagnostics") or [])}
            for req_code in check.get("required_diagnostics") or []:
                if req_code not in actual_diag:
                    failures.append(f"{prefix}.diagnostics: missing {req_code!r} in {sorted(actual_diag)}")

            if (obj := res.get("objective")) is not None:
                for key in ("skill", "test_name", "distinct_parts"):
                    if key in check:
                        chk_eq(f"{prefix}.{key}", obj.get(key), check[key])
                for key in ("question_count", "raw_score"):
                    if key in check:
                        chk_eq(f"{prefix}.{key}", obj.get(key), int(check[key]))
                if "q_nums_range" in check:
                    lo, hi = check["q_nums_range"]
                    chk_eq(f"{prefix}.q_nums", obj.get("q_nums"), list(range(int(lo), int(hi) + 1)))
                actual_qt = set(obj.get("question_types") or [])
                for qt in check.get("required_question_types") or []:
                    if qt not in actual_qt:
                        failures.append(f"{prefix}.question_types: missing {qt!r} in {sorted(actual_qt)}")
                mats = obj.get("materials") or []
                audio_urls = [str(m.get("audio_url") or "") for m in mats if m.get("audio_url")]
                all_imgs = [u for m in mats for u in (m.get("image_urls") or [])]
                for ckey, val in (
                    ("min_material_count", len(mats)),
                    ("min_content_blocks", sum(int(m.get("content_block_count") or 0) for m in mats)),
                    ("min_question_groups", sum(int(m.get("question_group_count") or 0) for m in mats)),
                    ("min_explanations", int(obj.get("explanation_count") or 0)),
                    ("min_audio_url_count", len(audio_urls)),
                ):
                    if ckey in check:
                        chk_min(f"{prefix}.{ckey}", val, int(check[ckey]))
                if "material_title_contains" in check:
                    needle = str(check["material_title_contains"]).lower()
                    titles = [str(m.get("title") or "") for m in mats]
                    if not any(needle in t.lower() for t in titles):
                        failures.append(f"{prefix}.material_title: expected {needle!r} in {titles}")
                if "required_audio_url_substring" in check and not any(
                    str(check["required_audio_url_substring"]) in u for u in audio_urls
                ):
                    failures.append(
                        f"{prefix}.audio_url: missing {check['required_audio_url_substring']!r} in {audio_urls}"
                    )
                if "required_image_url_substring" in check and not any(
                    str(check["required_image_url_substring"]) in u for u in all_imgs
                ):
                    failures.append(
                        f"{prefix}.image_urls: missing {check['required_image_url_substring']!r} in {all_imgs}"
                    )
                if "forbidden_image_url_substring" in check and any(
                    str(check["forbidden_image_url_substring"]) in u for u in all_imgs
                ):
                    failures.append(
                        f"{prefix}.image_urls: forbidden noise {check['forbidden_image_url_substring']!r} found in {all_imgs}"
                    )

            if (wr := res.get("writing")) is not None:
                for key in ("task_type", "test_name"):
                    if key in check:
                        chk_eq(f"{prefix}.{key}", wr.get(key), check[key])
                for ckey, field in (("min_paragraphs", "paragraph_count"), ("min_word_count", "word_count")):
                    if ckey in check:
                        chk_min(f"{prefix}.{ckey}", int(wr.get(field) or 0), int(check[ckey]))
                if "essay_contains" in check and str(check["essay_contains"]) not in str(wr.get("essay_text") or ""):
                    failures.append(f"{prefix}.essay_contains: missing expected excerpt")
                wr_imgs = ([wr["image_url"]] if wr.get("image_url") else []) + list(wr.get("extra_image_urls") or [])
                if "expected_image_count" in check:
                    chk_eq(f"{prefix}.image_count", len(wr_imgs), int(check["expected_image_count"]), f" ({wr_imgs})")
                req_img = check.get("required_image_url_substring")
                if req_img is not None and str(req_img) not in str(wr.get("image_url") or ""):
                    failures.append(f"{prefix}.image_url: missing {req_img!r}")
                req_extra = check.get("required_extra_image_substring")
                if req_extra is not None and not any(str(req_extra) in u for u in (wr.get("extra_image_urls") or [])):
                    failures.append(f"{prefix}.extra_image_urls: missing {req_extra!r}")
                if "forbidden_image_url_substring" in check and any(
                    str(check["forbidden_image_url_substring"]) in u for u in wr_imgs
                ):
                    failures.append(
                        f"{prefix}.image_urls: forbidden noise {check['forbidden_image_url_substring']!r} found in {wr_imgs}"
                    )

            if (sp := res.get("speaking")) is not None:
                for ckey, field in (
                    ("question_count", "question_count"),
                    ("recorded_count", "recorded_question_count"),
                    ("prompt_audio_count", "prompt_audio_count"),
                ):
                    if ckey in check:
                        chk_eq(f"{prefix}.speaking.{ckey}", int(sp.get(field) or 0), int(check[ckey]))
                user_audios = [str(q.get("user_audio_url") or "") for q in (sp.get("questions") or [])]
                for req_sub in check.get("required_user_audio_substrings") or []:
                    if not any(req_sub in u for u in user_audios):
                        failures.append(f"{prefix}.speaking.user_audio: missing {req_sub!r} in {user_audios}")
                for bad_sub in check.get("forbidden_user_audio_substrings") or []:
                    if any(bad_sub in u for u in user_audios):
                        failures.append(
                            f"{prefix}.speaking.user_audio: stale/bleed audio {bad_sub!r} found in {user_audios}"
                        )

        for bleed in l2_exp.get("bleed_checks") or []:
            t_idx = int(bleed["task_index"])
            if t_idx >= len(l2_results):
                continue
            res = l2_results[t_idx]
            haystack_parts: list[str] = []
            if obj := res.get("objective"):
                haystack_parts.append(str(obj.get("test_name") or ""))
                haystack_parts.extend(str(m.get("title") or "") for m in (obj.get("materials") or []))
                actual_q_nums = set(obj.get("q_nums") or [])
                for bad_q in bleed.get("forbidden_q_nums") or []:
                    if int(bad_q) in actual_q_nums:
                        failures.append(f"bleed.task[{t_idx}]: forbidden q_num {bad_q} leaked into task")
            if sp := res.get("speaking"):
                haystack_parts.append(str(sp.get("topic_title") or ""))
                actual_keys = {str(q.get("source_question_key") or "") for q in (sp.get("questions") or [])}
                for bad_key in bleed.get("forbidden_question_keys") or []:
                    if bad_key in actual_keys:
                        failures.append(f"bleed.task[{t_idx}]: forbidden speaking key {bad_key!r} leaked into task")
            haystack = " ".join(haystack_parts).lower()
            for bad_title in bleed.get("forbidden_titles") or []:
                if str(bad_title).lower() in haystack:
                    failures.append(
                        f"bleed.task[{t_idx}]: forbidden title token {bad_title!r} leaked into {haystack!r}"
                    )

    return failures


def _execute_cases(case_ids: list[str] | None = None, bridge_js: Path = BRIDGE_JS) -> dict[str, list[str]]:
    cases = _load_cases(case_ids=case_ids)
    assert cases, "No capture regression cases found"

    needs_layer2 = any((c.get("layer2") or {}).get("source", "none") != "none" for c in cases)
    swift_bin = _ensure_swift_layer2_binary() if needs_layer2 else None

    l1_outputs: dict[str, dict[str, Any]] = {}
    layer2_tasks: list[dict[str, Any]] = []
    case_task_ids: dict[str, list[str]] = {}

    for case in cases:
        cid = str(case["id"])
        l1_out = (
            run_bridge_harness(case["layer1"], bridge_js=bridge_js, timeout=25.0)
            if case.get("layer1")
            else {"skipped": True}
        )
        l1_outputs[cid] = l1_out

        l2_cfg = case.get("layer2") or {"source": "none"}
        src_mode = l2_cfg.get("source", "none")
        persist = bool(l2_cfg.get("persist", True))
        check_local_media = bool(l2_cfg.get("check_local_media_cache", False))
        db_name = f"{cid}.db"
        tids: list[str] = []

        def add_task(
            tid: str,
            payload_str: str,
            *,
            _tids: list[str] = tids,
            _db_name: str = db_name,
            _persist: bool = persist,
            _check_local_media: bool = check_local_media,
        ) -> None:
            _tids.append(tid)
            layer2_tasks.append(
                {
                    "task_id": tid,
                    "db_name": _db_name,
                    "payload_json": payload_str,
                    "persist": _persist,
                    "check_local_media_cache": _check_local_media,
                }
            )

        if src_mode == "layer1_captures":
            for idx, rec in enumerate(l1_out.get("autoCaptureCaptures") or []):
                add_task(f"{cid}::cap_{idx}", json.dumps(rec.get("message"), ensure_ascii=False))
        elif src_mode == "layer1_last_capture":
            if captures := (l1_out.get("autoCaptureCaptures") or []):
                add_task(f"{cid}::last", json.dumps(captures[-1].get("message"), ensure_ascii=False))
        elif src_mode == "static_payloads":
            for idx, raw_payload in enumerate(l2_cfg.get("payloads") or []):
                add_task(
                    f"{cid}::static_{idx}",
                    raw_payload if isinstance(raw_payload, str) else json.dumps(raw_payload, ensure_ascii=False),
                )
        case_task_ids[cid] = tids

    l2_by_task: dict[str, dict[str, Any]] = {}
    if layer2_tasks:
        assert swift_bin is not None
        with tempfile.TemporaryDirectory(prefix="ielts-capture-reg-db-") as tmpdir:
            db_dir = Path(tmpdir)
            template_db = db_dir / "_template.db"
            init_db(template_db)
            for db_name in {t["db_name"] for t in layer2_tasks}:
                shutil.copy2(template_db, db_dir / db_name)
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
    def test_capture_regression_case(self, case_id: str, capture_regression_results: dict[str, list[str]]) -> None:
        failures = capture_regression_results[case_id]
        assert not failures, f"Capture regression '{case_id}' failed:\n  - " + "\n  - ".join(failures)


class TestCaptureRegressionGuards:
    def test_p3_host_kvo_fallback_regression_is_detected(self, tmp_path: Path) -> None:
        original_js = BRIDGE_JS.read_text(encoding="utf-8")
        assert "syncRouteFromHost," in original_js or "syncRouteFromHost:" in original_js
        sabotaged_path = tmp_path / "sabotaged_bridge_no_kvo.js"
        sabotaged_path.write_text(re.sub(r"\bsyncRouteFromHost\b\s*,", "", original_js), encoding="utf-8")
        failures = _execute_cases(case_ids=["c16_t2_r_p3_host_kvo_fallback"], bridge_js=sabotaged_path)[
            "c16_t2_r_p3_host_kvo_fallback"
        ]
        assert failures, "Expected c16_t2_r_p3_host_kvo_fallback to fail when syncRouteFromHost is removed"

    def test_p2_end_cached_reuse_regression_is_detected(self, tmp_path: Path) -> None:
        original_js = BRIDGE_JS.read_text(encoding="utf-8")
        marker = "function isExactResultIdMatchedEntry("
        assert marker in original_js
        brace_idx = original_js.index("{", original_js.index(marker))
        sabotaged_path = tmp_path / "sabotaged_bridge_no_end_reuse.js"
        sabotaged_path.write_text(
            original_js[: brace_idx + 1] + " return false; " + original_js[brace_idx + 1 :], encoding="utf-8"
        )
        failures = _execute_cases(case_ids=["c16_t2_r_p2_end_cached_reuse"], bridge_js=sabotaged_path)[
            "c16_t2_r_p2_end_cached_reuse"
        ]
        assert failures, "Expected c16_t2_r_p2_end_cached_reuse to fail when exact resultId cache reuse is disabled"

    def test_regression_harnesses_remain_offline_and_local_only(self) -> None:
        forbidden = (
            r"\bagy\s+-p\b",
            r"api\.openai\.com",
            r"api\.anthropic\.com",
            r"generativelanguage\.googleapis\.com",
            r"urllib\.request",
            r"\bimport\s+requests\b",
            r"URLSession\.shared",
        )
        for path in (BRIDGE_HARNESS_JS, SWIFT_LAYER2_SRC):
            src = path.read_text(encoding="utf-8")
            for pat in forbidden:
                assert not re.search(pat, src), f"Forbidden network/AI pattern {pat!r} in {path}"
