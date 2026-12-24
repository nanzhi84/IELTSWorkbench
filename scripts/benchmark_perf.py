#!/usr/bin/env python3
from __future__ import annotations

import argparse
from contextlib import closing
import ctypes
import fnmatch
import hashlib
import json
import math
import os
import platform
import re
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any
from urllib.parse import quote

_SCRIPTS_DIR = Path(__file__).resolve().parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

from _common import (
    APP_DIR,
    REPO_ROOT,
    STALE_APP_ENV_KEYS,
    WINDOW_PROBE_SWIFT,
    StaleBinaryError,
    collect_git_metadata,
    compile_window_probe,
    resolve_workbench_binaries,
    strip_stale_app_env,
)

APP_SOURCES = APP_DIR / "Sources"
VIEWS_DIR = APP_SOURCES / "Views"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
BUILD_APP_SCRIPT = APP_DIR / "scripts" / "build_app.sh"
PROD_DB_PATH = REPO_ROOT / "data" / "ielts.db"
FIXTURES_DIR = REPO_ROOT / "tests" / "fixtures"

SCHEMA_VERSION = "1.0.0"
LOWER_IS_BETTER = "lower_is_better"
HIGHER_IS_BETTER = "higher_is_better"
REGRESSION_EXIT_CODE = 2
RUSAGE_INFO_V4 = 4
PROC_PIDTASKINFO = 4

_STALE_APP_ENV_KEYS: tuple[str, ...] = STALE_APP_ENV_KEYS
_NATIVE_WINDOW_PROBE_SWIFT = WINDOW_PROBE_SWIFT


def _mb(n_bytes: float, ndigits: int = 2) -> float:
    return round(n_bytes / (1024**2), ndigits)


def _kb(n_bytes: float, ndigits: int = 2) -> float:
    return round(n_bytes / 1024.0, ndigits)


def _ms(ns: float, ndigits: int = 2) -> float:
    return round(ns / 1e6, ndigits)


def _run(
    cmd: list[str],
    *,
    timeout: float = 10.0,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        input=input_text,
        cwd=str(cwd) if cwd is not None else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def _write_text(path: Path, content: str) -> Path:
    resolved = path.expanduser().resolve()
    resolved.parent.mkdir(parents=True, exist_ok=True)
    resolved.write_text(content, encoding="utf-8")
    return resolved


class MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


class RusageInfoV4(ctypes.Structure):
    _fields_ = [("ri_uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in (
            "ri_user_time",
            "ri_system_time",
            "ri_pkg_idle_wkups",
            "ri_interrupt_wkups",
            "ri_pageins",
            "ri_wired_size",
            "ri_resident_size",
            "ri_phys_footprint",
            "ri_proc_start_abstime",
            "ri_proc_exit_abstime",
            "ri_child_user_time",
            "ri_child_system_time",
            "ri_child_pkg_idle_wkups",
            "ri_child_interrupt_wkups",
            "ri_child_pageins",
            "ri_child_elapsed_abstime",
            "ri_diskio_bytesread",
            "ri_diskio_byteswritten",
            "ri_cpu_time_qos_default",
            "ri_cpu_time_qos_maintenance",
            "ri_cpu_time_qos_background",
            "ri_cpu_time_qos_utility",
            "ri_cpu_time_qos_legacy",
            "ri_cpu_time_qos_user_initiated",
            "ri_cpu_time_qos_user_interactive",
            "ri_billed_system_time",
            "ri_serviced_system_time",
            "ri_logical_writes",
            "ri_lifetime_max_phys_footprint",
            "ri_instructions",
            "ri_cycles",
            "ri_billed_energy",
            "ri_serviced_energy",
            "ri_interval_max_phys_footprint",
            "ri_runnable_time",
        )
    ]


class ProcTaskInfo(ctypes.Structure):
    _U64_FIELDS = (
        "pti_virtual_size",
        "pti_resident_size",
        "pti_total_user",
        "pti_total_system",
        "pti_threads_user",
        "pti_threads_system",
    )
    _I32_FIELDS = (
        "pti_policy",
        "pti_faults",
        "pti_pageins",
        "pti_cow_faults",
        "pti_messages_sent",
        "pti_messages_received",
        "pti_syscalls_mach",
        "pti_syscalls_unix",
        "pti_csw",
        "pti_threadnum",
        "pti_numrunning",
        "pti_priority",
    )
    _fields_ = [*((n, ctypes.c_uint64) for n in _U64_FIELDS), *((n, ctypes.c_int32) for n in _I32_FIELDS)]


@dataclass
class ProcessSample:
    pid: int
    timestamp_s: float
    user_time_ns: float
    system_time_ns: float
    phys_footprint_bytes: int
    peak_footprint_bytes: int
    resident_bytes: int
    pkg_idle_wakeups: int
    interrupt_wakeups: int
    logical_writes_bytes: int
    diskio_bytes_written: int
    diskio_bytes_read: int
    billed_energy_nj: int
    serviced_energy_nj: int
    qos_user_interactive_ns: float
    qos_user_initiated_ns: float
    qos_default_ns: float
    qos_utility_ns: float
    qos_background_ns: float
    qos_maintenance_ns: float
    thread_count: int
    context_switches: int
    pageins: int

    @property
    def total_cpu_ns(self) -> float:
        return self.user_time_ns + self.system_time_ns

    @property
    def total_energy_nj(self) -> int:
        return self.billed_energy_nj + self.serviced_energy_nj


class DarwinTelemetry:
    def __init__(self) -> None:
        self._available = sys.platform == "darwin"
        self._lib: ctypes.CDLL | None = None
        self._ns_per_tick = 1.0
        if self._available:
            try:
                lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
                tb = MachTimebaseInfo()
                if lib.mach_timebase_info(ctypes.byref(tb)) == 0 and tb.denom > 0:
                    self._ns_per_tick = float(tb.numer) / float(tb.denom)
                self._lib = lib
            except OSError:
                self._available = False

    @property
    def available(self) -> bool:
        return self._available and self._lib is not None

    def ticks_to_ns(self, ticks: int) -> float:
        return float(ticks) * self._ns_per_tick

    def sample_pid(self, pid: int) -> ProcessSample | None:
        if not self.available or self._lib is None or pid <= 0:
            return None
        ri = RusageInfoV4()
        if self._lib.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(RUSAGE_INFO_V4), ctypes.byref(ri)) != 0:
            return None
        pti = ProcTaskInfo()
        task_rc = self._lib.proc_pidinfo(
            ctypes.c_int(pid),
            ctypes.c_int(PROC_PIDTASKINFO),
            ctypes.c_uint64(0),
            ctypes.byref(pti),
            ctypes.c_int(ctypes.sizeof(pti)),
        )
        ok_task = task_rc == ctypes.sizeof(pti)
        return ProcessSample(
            pid=pid,
            timestamp_s=time.monotonic(),
            user_time_ns=self.ticks_to_ns(ri.ri_user_time),
            system_time_ns=self.ticks_to_ns(ri.ri_system_time),
            phys_footprint_bytes=int(ri.ri_phys_footprint),
            peak_footprint_bytes=int(ri.ri_lifetime_max_phys_footprint),
            resident_bytes=int(ri.ri_resident_size),
            pkg_idle_wakeups=int(ri.ri_pkg_idle_wkups),
            interrupt_wakeups=int(ri.ri_interrupt_wkups),
            logical_writes_bytes=int(ri.ri_logical_writes),
            diskio_bytes_written=int(ri.ri_diskio_byteswritten),
            diskio_bytes_read=int(ri.ri_diskio_bytesread),
            billed_energy_nj=int(ri.ri_billed_energy),
            serviced_energy_nj=int(ri.ri_serviced_energy),
            qos_user_interactive_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_user_interactive),
            qos_user_initiated_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_user_initiated),
            qos_default_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_default),
            qos_utility_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_utility),
            qos_background_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_background),
            qos_maintenance_ns=self.ticks_to_ns(ri.ri_cpu_time_qos_maintenance),
            thread_count=int(pti.pti_threadnum) if ok_task else 0,
            context_switches=int(pti.pti_csw) if ok_task else 0,
            pageins=int(ri.ri_pageins),
        )

    @staticmethod
    def _ps_table() -> list[tuple[int, int, str]] | None:
        res = _run(["/bin/ps", "-axo", "pid=,ppid=,comm="], timeout=5)
        if res.returncode != 0:
            return None
        rows: list[tuple[int, int, str]] = []
        for line in res.stdout.splitlines():
            parts = line.strip().split(None, 2)
            if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
                rows.append((int(parts[0]), int(parts[1]), parts[2].strip()))
        return rows

    def discover_process_group(self, root_pid: int) -> list[tuple[int, str]]:
        rows = self._ps_table()
        if rows is None:
            return [(root_pid, "IELTSWorkbench")]
        children_by_ppid: dict[int, list[tuple[int, str]]] = {}
        comm_by_pid: dict[int, str] = {}
        for pid, ppid, comm in rows:
            comm_by_pid[pid] = comm
            children_by_ppid.setdefault(ppid, []).append((pid, comm))
        if root_pid not in comm_by_pid:
            return []
        visited = {root_pid}
        ordered = [(root_pid, comm_by_pid[root_pid])]
        for cur_pid, _ in ordered:
            for child_pid, child_comm in children_by_ppid.get(cur_pid, []):
                if child_pid not in visited:
                    visited.add(child_pid)
                    ordered.append((child_pid, child_comm))
        return ordered

    def discover_webkit_pids(self) -> dict[int, str]:
        return {pid: comm for pid, _, comm in (self._ps_table() or []) if "webkit" in comm.lower()}

    def sample_process_group(
        self,
        root_pid: int,
        *,
        preexisting_webkit_pids: set[int] | None = None,
    ) -> dict[int, tuple[str, ProcessSample]]:
        members = self.discover_process_group(root_pid)
        if preexisting_webkit_pids is not None:
            seen = {pid for pid, _ in members}
            members.extend(
                (p, c)
                for p, c in self.discover_webkit_pids().items()
                if p not in preexisting_webkit_pids and p not in seen
            )
        return {pid: (comm, s) for pid, comm in members if (s := self.sample_pid(pid)) is not None}


_PREMAIN_PROBE_C = r"""
#include <stdio.h>
#include <unistd.h>
#include <libproc.h>
#include <mach/mach_time.h>

__attribute__((constructor))
static void ielts_bench_premain_probe(void) {
    uint64_t now = mach_absolute_time();
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) == 0 && now >= ri.ri_proc_start_abstime) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        if (tb.denom > 0) {
            double ms = (double)(now - ri.ri_proc_start_abstime) * (double)tb.numer / (double)tb.denom / 1e6;
            fprintf(stderr, "IELTS_PREMAIN_MS=%.3f\n", ms);
            fflush(stderr);
        }
    }
}
"""


def _compile_probe(src: Path, code: str, cmd: list[str], out: Path, timeout: float = 30.0) -> Path | None:
    src.write_text(code, encoding="utf-8")
    res = _run(cmd, timeout=timeout)
    return out if (res.returncode == 0 and out.is_file()) else None


def compile_premain_probe_dylib(work_dir: Path) -> Path | None:
    if sys.platform != "darwin" or not Path("/usr/bin/clang").is_file():
        return None
    src, out = work_dir / "premain_probe.c", work_dir / "premain_probe.dylib"
    return _compile_probe(
        src,
        _PREMAIN_PROBE_C,
        ["/usr/bin/clang", "-shared", "-fPIC", "-O2", str(src), "-o", str(out)],
        out,
        timeout=20.0,
    )


def compile_native_window_probe(work_dir: Path) -> Path | None:
    return compile_window_probe(work_dir, filename="window_probe", timeout=30.0)


def sha256_file(path: Path) -> str | None:
    if not path.is_file():
        return None
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _seed_realistic_obs_rows(conn: sqlite3.Connection, *, scale: int) -> None:
    now_utc = datetime.now(timezone.utc)

    def _iso(dt: datetime) -> str:
        return dt.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"

    session_count = max(4, 4 * scale)
    session_rows: list[tuple[Any, ...]] = []
    session_ids: list[str] = []
    for s_idx in range(session_count):
        sid = f"bench-session-{s_idx + 1:03d}"
        session_ids.append(sid)
        # Keep the last session older than 120d so obs-prune exercises real deletions
        age_days = 125 + s_idx if s_idx == session_count - 1 else s_idx * 3
        started = now_utc - timedelta(days=age_days, hours=2)
        ended = started + timedelta(minutes=35)
        session_rows.append((sid, _iso(started), _iso(ended), "1.0.0", "100", "bench0000000", "macOS 15.0", "13.0"))
    conn.executemany(
        "INSERT INTO obs_sessions (session_id, started_at, ended_at, app_version, build_version, git_sha, os_version, schema_version) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
        session_rows,
    )

    ui_event_types = (
        "tab_switch",
        "review_select",
        "clip_create",
        "clip_recall",
        "drill_session",
        "drill_attempt",
        "ui_error",
    )
    ui_rows: list[tuple[Any, ...]] = []
    for idx in range(120 * scale):
        is_old = idx % 5 == 0
        sid = session_ids[-1] if is_old else session_ids[idx % (session_count - 1)]
        ts = _iso(now_utc - timedelta(days=(125 if is_old else idx % 20), minutes=idx % 120))
        ev = ui_event_types[idx % len(ui_event_types)]
        meta = json.dumps({"source": "bench", "outcome": "passed" if idx % 3 != 0 else "retry"}, separators=(",", ":"))
        ui_rows.append((sid, ts, ev, "practice_log", str((idx % 20) + 1), 15 + (idx % 180), meta))
    conn.executemany(
        "INSERT INTO obs_ui_events (session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json) "
        "VALUES (?, ?, ?, ?, ?, ?, ?);",
        ui_rows,
    )

    audio_rows: list[tuple[Any, ...]] = []
    for idx in range(40 * scale):
        is_old = idx % 5 == 0
        sid = session_ids[-1] if is_old else session_ids[idx % (session_count - 1)]
        ts = _iso(now_utc - timedelta(days=(200 if is_old else idx % 15), minutes=idx))
        start_s = float((idx % 12) * 15)
        audio_rows.append(
            (
                sid,
                ts,
                (idx % 10) + 1,
                (idx % 4) + 1,
                start_s,
                start_s + 12.5,
                1.0,
                "seek_anchor" if idx % 2 == 0 else "manual",
            )
        )
    conn.executemany(
        "INSERT INTO obs_audio_play_spans (session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
        audio_rows,
    )

    outcomes = ("saved", "updated", "skipped_duplicate", "saved", "parse_error")
    capture_rows: list[tuple[Any, ...]] = []
    for idx in range(30 * scale):
        is_old = idx % 6 == 0
        sid = session_ids[-1] if is_old else session_ids[idx % (session_count - 1)]
        ts = _iso(now_utc - timedelta(days=(200 if is_old else idx % 15), minutes=idx * 2))
        outcome = outcomes[idx % len(outcomes)]
        capture_rows.append(
            (
                f"bench-run-{idx + 1:04d}",
                sid,
                ts,
                f"https://ielts.koolearn.com/practice/result/{idx + 1}",
                "listening_result" if idx % 2 == 0 else "reading_result",
                f"bench-fp-{idx + 1}",
                outcome,
                12.5 + (idx % 25),
                40.0 + (idx % 60),
                3.2 + (idx % 10),
                4096 + idx * 128,
                "parse_empty" if outcome == "parse_error" else None,
                "synthetic bench parse error" if outcome == "parse_error" else None,
                None,
                '{"question_count":40}',
                "[]",
                2,
                4,
                "{}",
                (idx % 20) + 1,
                "practice_logs",
                f"grp-{idx // 2}",
                "bridge_json",
            )
        )
    conn.executemany(
        "INSERT INTO obs_capture_runs ("
        "run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome, "
        "parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id, "
        "quality_json, anomalies_json, richness_before, richness_after, meta_json, "
        "saved_log_id, target_table, attempt_group_id, parse_source"
        ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        capture_rows,
    )

    perf_specs = (
        ("launch", "tti_ms", 240.0, "ms"),
        ("launch", "first_frame_ms", 145.0, "ms"),
        ("fluidity", "hang_ms", 18.0, "ms"),
        ("fluidity", "view_render_ms", 9.5, "ms"),
        ("memory", "phys_footprint_bytes", 110.0 * 1024 * 1024, "bytes"),
        ("cpu", "active_cpu_pct", 1.8, "pct"),
        ("energy", "idle_wakeups_per_s", 1.2, "per_s"),
        ("disk", "db_wal_bytes", 128.0 * 1024, "bytes"),
    )
    perf_rows: list[tuple[Any, ...]] = []
    for idx in range(160 * scale):
        is_old = idx % 5 == 0
        sid = session_ids[-1] if is_old else session_ids[idx % (session_count - 1)]
        ts = _iso(now_utc - timedelta(days=(125 if is_old else idx % 20), seconds=idx * 17))
        kind, metric, base_val, unit = perf_specs[idx % len(perf_specs)]
        val = round(base_val * (0.85 + (idx % 7) * 0.05), 3)
        perf_rows.append((sid, ts, kind, metric, val, unit, '{"source":"bench"}'))
    conn.executemany(
        "INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json) "
        "VALUES (?, ?, ?, ?, ?, ?, ?);",
        perf_rows,
    )


def build_scaled_benchmark_db(db_path: Path, *, scale: int = 1, seed_obs: bool = False) -> dict[str, int]:
    scale = max(1, int(scale))
    for p in (db_path, Path(f"{db_path}-wal"), Path(f"{db_path}-shm")):
        p.unlink(missing_ok=True)

    res = _run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env={**os.environ, "IELTS_DB_PATH": str(db_path)},
        cwd=REPO_ROOT,
        timeout=30,
    )
    if res.returncode != 0:
        raise RuntimeError(f"init_db.py failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")

    error_types = ("lost_track", "distractor", "spelling_form", "single_miss", "locator_miss", "paraphrase_miss")
    writing_essay = (
        "The charts compare household appliance ownership and weekly housework hours from 1920 to 2019. "
        "Overall, adoption of refrigerators and vacuum cleaners rose rapidly while domestic chores declined sharply. "
        "In 1920, washing machines stood at 40 percent before climbing steadily to 75 percent by 2019."
    )
    writing_review_json = json.dumps(
        {
            "overall_verdict": "Clear overview with accurate trend comparisons.",
            "criteria": [
                {"code": "TA", "score": 6.5, "summary": "Covers main trends accurately."},
                {"code": "CC", "score": 6.5, "summary": "Logical paragraph progression."},
                {"code": "LR", "score": 6.0, "summary": "Good range of trend verbs."},
                {"code": "GRA", "score": 6.0, "summary": "Mostly accurate complex sentences."},
            ],
            "paragraphs": [
                {
                    "index": 1,
                    "role": "overview",
                    "original": writing_essay,
                    "diagnosis": "Replace informal phrasing with precise academic collocations.",
                    "inline_fixes": [],
                    "revised": writing_essay,
                    "upgraded": "The charts illustrate clear long-term gains in household appliance ownership alongside falling domestic workload.",
                    "upgrade_highlights": ["long-term gains", "falling domestic workload"],
                }
            ],
            "model_essay": [
                "The two line graphs compare the proportion of households owning three electrical appliances."
            ],
            "clippable_phrases": [],
            "next_rules": [{"title": "Check agreement", "detail": "Verify subject-verb agreement in complex clauses."}],
        },
        ensure_ascii=False,
    )
    speaking_review_json = json.dumps(
        {
            "overall_verdict": "Fluent delivery with minor tense slips in Part 3.",
            "criteria": [
                {"code": "FC", "score": 6.5, "summary": "Steady flow with minor hesitation."},
                {"code": "LR", "score": 6.5, "summary": "Effective everyday topic vocabulary."},
                {"code": "GRA", "score": 6.0, "summary": "Mostly accurate simple and compound structures."},
                {"code": "P", "score": 6.5, "summary": "Generally clear stress and rhythm."},
            ],
            "next_rules": [{"title": "Upgrade collocations", "detail": "Use consolidated academic phrases in Part 3."}],
        },
        ensure_ascii=False,
    )
    speaking_turn_analysis_json = json.dumps(
        {
            "verdict": "自然流畅；可将 study notes 升档为 consolidated revision notes。",
            "inline_fixes": [],
            "upgraded_transcript": "I rely on consolidated revision notes to review academic passages efficiently.",
            "upgrade_highlights": ["consolidated revision notes"],
            "clippable_phrases": [],
        },
        ensure_ascii=False,
    )
    sample_blocks = json.dumps(
        [
            {
                "id": f"p{b}",
                "label": chr(64 + b),
                "text": f"Paragraph {chr(64 + b)} examines sustainable urban transit networks, commuter habits, and municipal energy conservation across metropolitan regions.",
            }
            for b in range(1, 6)
        ],
        ensure_ascii=False,
    )
    sample_groups = json.dumps(
        [
            {
                "index": 0,
                "title": "Questions 1–10",
                "instructions": "Complete the notes below. Write ONE WORD ONLY.",
                "question_numbers": list(range(1, 11)),
            }
        ],
        ensure_ascii=False,
    )

    def _date(idx: int) -> str:
        return f"2026-{((idx - 1) // 28) % 12 + 1:02d}-{(idx - 1) % 28 + 1:02d}"

    with closing(sqlite3.connect(str(db_path), timeout=10.0)) as conn:
        for pragma in (
            "PRAGMA foreign_keys = ON;",
            "PRAGMA busy_timeout = 5000;",
            "PRAGMA synchronous = OFF;",
            "PRAGMA journal_mode = WAL;",
        ):
            conn.execute(pragma)

        w_sub_sql = (
            "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, "
            "status, band_overall, tr_score, cc_score, lr_score, gra_score, review_json, capture_fingerprint) "
            "VALUES (?, ?, ?, 'Summarize the information by selecting and reporting the main features.', ?, ?, 1200, "
            "'graded', ?, 6.0, 6.5, 6.0, 6.0, ?, ?);"
        )
        for idx in range(1, 10 * scale + 1):
            book, test_no, task_num = 15 + (idx % 5), ((idx - 1) % 4) + 1, 1 if idx % 2 == 1 else 2
            canon_name = f"剑{book} Test {test_no} Task {task_num}"
            test_name = canon_name if idx % 3 != 0 else f"剑{book} C{book}-T{test_no}-T{task_num}"
            band, fp = 6.0 + (idx % 3) * 0.5, f"bench-writing-{idx}"
            conn.execute(
                w_sub_sql,
                (
                    _date(idx),
                    f"task{task_num}",
                    test_name,
                    writing_essay,
                    186 + (idx % 60),
                    band,
                    writing_review_json,
                    fp,
                ),
            )

        turn_rows: list[tuple[Any, ...]] = []
        s_sess_sql = (
            "INSERT INTO speaking_sessions (practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score, review_json) "
            "VALUES (?, ?, 'graded', ?, ?, ?, 6.0, 6.5, ?);"
        )
        for idx in range(1, 10 * scale + 1):
            band, topic = 6.0 + (idx % 3) * 0.5, f"话题演练 #{idx} / Technology & Work"
            sess_id = int(
                conn.execute(s_sess_sql, (_date(idx), topic, band, band, band, speaking_review_json)).lastrowid
            )
            turn_rows.extend(
                (
                    sess_id,
                    part,
                    f"Part {part} prompt for session {idx}",
                    f"I rely on structured study notes to review academic passages efficiently in session {idx}.",
                    speaking_turn_analysis_json,
                )
                for part in (1, 2, 3)
            )
        conn.executemany(
            "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript, analysis_json) VALUES (?, ?, 1, ?, ?, ?);",
            turn_rows,
        )

        objective_count, question_rows, material_rows = 40 * scale, [], []
        half = objective_count // 2
        obj_log_sql = (
            "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint) "
            "VALUES (?, ?, ?, ?, ?, ?);"
        )
        for idx in range(1, objective_count + 1):
            is_l = idx <= half
            skill, skill_idx, n_parts = ("listening", idx, 4) if is_l else ("reading", idx - half, 3)
            book, test_no, part_no = 15 + (skill_idx % 5), (skill_idx % 4) + 1, (skill_idx % n_parts) + 1
            test_name = f"剑{book} Test {test_no} {'Part' if is_l else 'Passage'} {part_no}"
            log_id = int(
                conn.execute(
                    obj_log_sql,
                    (_date(idx), skill, test_name, 26 + (idx % 12), 6.0 + (idx % 4) * 0.5, f"bench-{skill}-{idx}"),
                ).lastrowid
            )
            if skill_idx <= 20 * scale and idx % 2 == 1:
                material_rows.append((log_id, part_no, f"Material Title for {test_name}", sample_blocks, sample_groups))
            for q in range(1, 51):
                ok = 1 if q % 4 != 0 else 0
                err = "" if ok else error_types[(idx + q) % len(error_types)]
                question_rows.append(
                    (
                        log_id,
                        q,
                        ((q - 1) % n_parts) + 1,
                        "gap_fill" if q % 2 == 0 else "mcq",
                        f"Question {q} stem regarding sustainable urban transit policy.",
                        f"ans{q}" if ok else f"wrong{q}",
                        f"ans{q}",
                        ok,
                        1 if (ok and q % 11 == 0) else 0,
                        err,
                        err,
                        "" if ok else f"Missed key paraphrase near item {q}.",
                        0,
                        '{"block_id":"p1","quote":"sustainable urban transit networks"}',
                    )
                )

        conn.executemany(
            "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, correct_answer, "
            "is_correct, is_guessed, auto_error_type, agy_error_type, agy_diagnosis, group_index, evidence_anchor_json) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            question_rows,
        )
        conn.executemany(
            "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json) VALUES (?, ?, ?, ?, ?);",
            material_rows,
        )

        skills, clip_rows = ("listening", "reading", "writing", "speaking"), []
        for idx in range(1, 500 * scale + 1):
            skill, book, test_no = skills[idx % 4], 15 + (idx % 5), (idx % 4) + 1
            term = f"collocation_{idx:04d}"
            sentence = f"Researchers emphasize that {term} significantly improves empirical accuracy in study {idx}."
            h_start = sentence.index(term)
            if skill == "writing":
                t_no = 1 if idx % 2 == 1 else 2
                src_test = (
                    f"剑{book} Test {test_no} Task {t_no}" if idx % 3 != 0 else f"剑{book} C{book}-T{test_no}-T{t_no}"
                )
            elif skill == "listening":
                src_test = f"剑{book} Test {test_no} Part {(idx % 4) + 1}"
            elif skill == "reading":
                src_test = f"剑{book} Test {test_no} Passage {(idx % 3) + 1}"
            else:
                src_test = f"话题演练 #{(idx % 10) + 1} / Technology & Work"
            clip_rows.append(
                (
                    term,
                    sentence,
                    h_start,
                    h_start + len(term),
                    f"Usage note for {term}" if idx % 3 == 0 else "",
                    f"学术搭配 #{idx}（用于高频替换与精准表达）",
                    skill,
                    src_test,
                    f"https://ielts.koolearn.com/practice/{idx}",
                    1 if idx % 5 == 0 else 0,
                    idx % 3,
                    idx % 4,
                )
            )
        conn.executemany(
            "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, "
            "note, meaning, skill, source_test, source_url, is_mastered, recall_streak, priority) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            clip_rows,
        )

        if seed_obs:
            _seed_realistic_obs_rows(conn, scale=scale)

        conn.commit()
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        conn.execute("PRAGMA synchronous = NORMAL;")
        tables: tuple[str, ...] = (
            "practice_logs",
            "question_items",
            "practice_materials",
            "writing_submissions",
            "speaking_sessions",
            "speaking_turns",
            "study_clips",
        )
        if seed_obs:
            tables = (
                *tables,
                "obs_sessions",
                "obs_ui_events",
                "obs_audio_play_spans",
                "obs_capture_runs",
                "obs_perf_samples",
            )
        return {t: int(conn.execute(f"SELECT COUNT(*) FROM {t};").fetchone()[0]) for t in tables}


def resolve_binaries(
    *,
    config: str = "auto",
    explicit_app: Path | None = None,
    explicit_cli: Path | None = None,
    check_app_freshness: bool = False,
    allow_stale: bool = False,
) -> dict[str, Any]:
    return resolve_workbench_binaries(
        config=config,
        explicit_app=explicit_app,
        explicit_cli=explicit_cli,
        repo_root=REPO_ROOT,
        check_app_freshness=check_app_freshness,
        allow_stale=allow_stale,
    )


def build_products(config: str) -> dict[str, Any]:
    effective = "release" if config in ("auto", "release") else "debug"
    t0 = time.monotonic()
    steps = (
        [
            (["/bin/bash", str(BUILD_APP_SCRIPT), "--release"], "Release app build"),
            (
                ["swift", "build", "-c", "release", "--package-path", str(APP_DIR), "--product", "ielts-cli"],
                "Release ielts-cli build",
            ),
        ]
        if effective == "release"
        else [
            (["swift", "build", "--package-path", str(APP_DIR), "-Xswiftc", "-warnings-as-errors"], "Debug swift build")
        ]
    )
    for cmd, label in steps:
        res = _run(cmd, cwd=REPO_ROOT, timeout=300)
        if res.returncode != 0:
            raise RuntimeError(f"{label} failed:\n{res.stdout}\n{res.stderr}")
    return {"built_config": effective, "build_elapsed_s": round(time.monotonic() - t0, 2)}


def parse_dyld_statistics(stderr_text: str) -> dict[str, float] | None:
    if not stderr_text:
        return None
    out: dict[str, float] = {}
    unit_pat = r"(milliseconds?|ms|seconds?|s)"
    for key, label_pat in (
        ("total_pre_main_ms", r"Total pre-main time:\s*([0-9.]+)\s*"),
        ("dylib_loading_ms", r"dylib loading time:\s*([0-9.]+)\s*"),
        ("rebase_binding_ms", r"rebase/binding time:\s*([0-9.]+)\s*"),
        ("objc_setup_ms", r"ObjC setup time:\s*([0-9.]+)\s*"),
        ("initializer_ms", r"initializer time:\s*([0-9.]+)\s*"),
    ):
        m = re.search(rf"{label_pat}{unit_pat}\b", stderr_text, re.IGNORECASE)
        if m:
            val = float(m.group(1))
            out[key] = round(val * 1000.0 if m.group(2).lower() in ("s", "second", "seconds") else val, 3)

    if "total_pre_main_ms" not in out:
        m_probe = re.search(r"IELTS_PREMAIN_MS=([0-9.]+)", stderr_text)
        if m_probe:
            out["total_pre_main_ms"] = round(float(m_probe.group(1)), 3)
            out["source_constructor_probe"] = 1.0
    return out or None


def parse_sample_output(sample_text: str) -> dict[str, Any]:
    empty = {
        "parsed": False,
        "total_main_samples": 0,
        "idle_samples": 0,
        "active_samples": 0,
        "main_thread_active_pct": None,
        "top_active_symbols": [],
    }
    lines = sample_text.splitlines()
    main_start, main_end, total_main_samples = -1, len(lines), 0

    for idx, line in enumerate(lines):
        if main_start == -1 and re.search(
            r"Thread_\d+(?::\s*Main Thread\b|\s+DispatchQueue_1:\s*com\.apple\.main-thread\b)", line
        ):
            main_start = idx
            if m_hdr := re.match(r"^\s*(\d+)\s+Thread_\d+", line):
                total_main_samples = int(m_hdr.group(1))
            continue
        if (
            main_start != -1
            and idx > main_start
            and (
                re.match(r"^\s*(?:\d+\s+)?Thread_\d+", line)
                or line.startswith(("Total number in stack", "Sort by top of stack", "Binary Images:"))
            )
        ):
            main_end = idx
            break

    if main_start == -1:
        return empty

    main_lines = lines[main_start:main_end]
    if total_main_samples <= 0:
        for ln in main_lines[1:6]:
            if m := re.match(r"^\s*[+|!: ]*\s*(\d+)\s+", ln):
                total_main_samples = int(m.group(1))
                break
    if total_main_samples <= 0:
        return empty

    idle_samples = 0
    leaf_counts: dict[str, int] = {}
    idle_markers = (
        "mach_msg2_trap",
        "mach_msg_trap",
        "__CFRunLoopServiceMachPort",
        "kevent_id",
        "__psynch_cvwait",
        "__ulock_wait",
        "semaphore_wait_trap",
    )
    app_hints = ("IELTSWorkbench", "IELTSData", "IELTSViews", "IELTSWeb", "sqlite3_", "CoreText", "NSLayoutManager")

    for ln in main_lines[1:]:
        if not (m := re.match(r"^\s*[+|!: ]*(\d+)\s+(.+)$", ln)):
            continue
        cnt, sym = int(m.group(1)), m.group(2).strip()
        if "mach_msg2_trap" in sym or "mach_msg_trap" in sym:
            idle_samples = max(idle_samples, cnt)
        if not any(marker in sym for marker in idle_markers) and any(h in sym for h in app_hints):
            clean_sym = re.sub(r"\s+\(in [^)]+\)\s+.*$", "", sym).strip()
            leaf_counts[clean_sym] = max(leaf_counts.get(clean_sym, 0), cnt)

    active_samples = max(0, total_main_samples - idle_samples)
    top_symbols = [
        {"symbol": sym, "samples": cnt}
        for sym, cnt in sorted(leaf_counts.items(), key=lambda kv: kv[1], reverse=True)[:10]
    ]
    return {
        "parsed": True,
        "total_main_samples": total_main_samples,
        "idle_samples": idle_samples,
        "active_samples": active_samples,
        "main_thread_active_pct": round(100.0 * active_samples / float(total_main_samples), 2),
        "top_active_symbols": top_symbols,
    }


def parse_macho_segments(binary_path: Path) -> dict[str, int]:
    res = _run(["/usr/bin/size", "-m", str(binary_path)], timeout=10)
    if res.returncode != 0:
        return {}
    return {
        m.group(1): int(m.group(2))
        for line in res.stdout.splitlines()
        if (m := re.match(r"^Segment\s+(__[A-Z0-9_]+):\s*(\d+)", line.strip()))
    }


def directory_size_bytes(path: Path) -> int:
    if not path.exists():
        return 0
    if path.is_file():
        return path.stat().st_size
    total = 0
    for root, _, files in os.walk(path):
        for fname in files:
            fpath = Path(root) / fname
            try:
                if not fpath.is_symlink():
                    total += fpath.stat().st_size
            except OSError:
                pass
    return total


def detect_thermal_state(window_probe_bin: Path | None) -> dict[str, Any]:
    state = "unknown"
    if window_probe_bin and window_probe_bin.is_file():
        r = _run([str(window_probe_bin), "thermal", "0"], timeout=5)
        if r.returncode == 0 and r.stdout.strip():
            state = r.stdout.strip().lower()
    pm_text = (_run(["/usr/bin/pmset", "-g", "therm"], timeout=5).stdout or "").strip()
    m = re.search(r"CPU_Speed_Limit\s*=\s*(\d+)", pm_text)
    return {
        "process_info_thermal_state": state,
        "cpu_speed_limit_pct": int(m.group(1)) if m else 100,
        "pmset_raw": pm_text[:300],
    }


def collect_host_metadata(bin_info: dict[str, Any], thermal: dict[str, Any]) -> dict[str, Any]:
    def _cmd_out(cmd: list[str]) -> str:
        try:
            r = _run(cmd, cwd=REPO_ROOT, timeout=5)
            return r.stdout.strip() if r.returncode == 0 else ""
        except Exception:
            return ""

    git_meta = collect_git_metadata()
    mem_bytes = _cmd_out(["/usr/sbin/sysctl", "-n", "hw.memsize"])
    ncpu = _cmd_out(["/usr/sbin/sysctl", "-n", "hw.ncpu"])
    return {
        "schema_version": SCHEMA_VERSION,
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        **git_meta,
        "macos_version": platform.mac_ver()[0],
        "machine": platform.machine(),
        "cpu_brand": _cmd_out(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"]),
        "cpu_cores": int(ncpu) if ncpu.isdigit() else os.cpu_count(),
        "memory_gb": round(int(mem_bytes) / (1024**3), 1) if mem_bytes.isdigit() else None,
        "build_config": bin_info["detected_config"],
        "app_binary": str(bin_info["app_binary"]) if bin_info["app_binary"] else None,
        "app_kind": bin_info["app_kind"],
        "cli_binary": str(bin_info["cli_binary"]) if bin_info["cli_binary"] else None,
        "cli_kind": bin_info["cli_kind"],
        "thermal_state": thermal["process_info_thermal_state"],
    }


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    k = (len(ordered) - 1) * (p / 100.0)
    f, c = math.floor(k), math.ceil(k)
    return ordered[int(k)] if f == c else ordered[f] * (c - k) + ordered[c] * (k - f)


def summarize_samples(values: list[float]) -> dict[str, float]:
    if not values:
        return {"count": 0, "min": 0.0, "median": 0.0, "mean": 0.0, "p95": 0.0, "max": 0.0}
    return {
        "count": len(values),
        "min": round(min(values), 3),
        "median": round(statistics.median(values), 3),
        "mean": round(statistics.mean(values), 3),
        "p95": round(percentile(values, 95), 3),
        "max": round(max(values), 3),
    }


def terminate_process(proc: subprocess.Popen[Any], timeout: float = 3.0) -> None:
    if proc.poll() is not None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            proc.kill()
            proc.wait(timeout=2.0)
        except Exception:
            pass
    except Exception:
        pass


def _load_perf_stability_helpers() -> tuple[Any, Any, Any]:
    tests_dir = str(REPO_ROOT / "tests")
    added = tests_dir not in sys.path
    if added:
        sys.path.insert(0, tests_dir)
    try:
        from test_design_system_lint import strip_swift_comments_and_strings
        from test_performance_stability import find_sync_main_thread_db_mutations, strip_js_comments_and_strings

        return find_sync_main_thread_db_mutations, strip_swift_comments_and_strings, strip_js_comments_and_strings
    except Exception:
        return None, None, None
    finally:
        if added and tests_dir in sys.path:
            sys.path.remove(tests_dir)


def run_static_energy_and_io_audit(app_bundle_dir: Path | None) -> dict[str, Any]:
    find_sync_db, strip_swift, strip_js = _load_perf_stability_helpers()
    timer_hits: list[str] = []
    observer_hits: list[str] = []
    blocker_hits: list[str] = []
    sync_db_hits: list[str] = []
    sync_file_hits: list[str] = []

    timer_re = re.compile(
        r"\b(?:Timer\s*\.\s*scheduledTimer|Timer\s*\.\s*publish|DispatchSource\s*\.\s*makeTimerSource|setInterval\s*\()"
    )
    app_nap_re = re.compile(r"\b(?:NSAppSleepDisabled|beginActivity\s*\(\s*options\s*:)")
    sync_file_io_re = re.compile(r"\b(?:Data\s*\(\s*contentsOf\s*:|NSImage\s*\(\s*contentsOf\s*:)")

    for src_path in sorted(APP_SOURCES.rglob("*")):
        if not src_path.is_file() or src_path.suffix not in (".swift", ".js"):
            continue
        rel = str(src_path.relative_to(REPO_ROOT))
        raw = src_path.read_text(encoding="utf-8", errors="replace")
        stripper = strip_swift if src_path.suffix == ".swift" else strip_js
        stripped = stripper(raw) if stripper else raw

        for idx, line in enumerate(stripped.splitlines(), start=1):
            if timer_re.search(line):
                timer_hits.append(f"{rel}:{idx}")
            if "new MutationObserver" in line:
                observer_hits.append(f"{rel}:{idx}")
            if app_nap_re.search(line):
                blocker_hits.append(f"{rel}:{idx}")

        if src_path.suffix == ".swift" and src_path.is_relative_to(VIEWS_DIR):
            if find_sync_db is not None:
                sync_db_hits.extend(find_sync_db(raw, rel))
            if not rel.endswith(("ReviewHelpers.swift", "GeistFonts.swift")):
                for m in sync_file_io_re.finditer(stripped):
                    sync_file_hits.append(f"{rel}:{stripped.count(chr(10), 0, m.start()) + 1}")

    plist_disables_app_nap = False
    if app_bundle_dir is not None:
        plist_path = app_bundle_dir / "Contents" / "Info.plist"
        if plist_path.is_file() and "NSAppSleepDisabled" in plist_path.read_text(encoding="utf-8", errors="replace"):
            plist_disables_app_nap = True
            blocker_hits.append(f"{plist_path}:NSAppSleepDisabled")

    return {
        "repeating_timer_sources": timer_hits,
        "repeating_timer_count": len(timer_hits),
        "mutation_observer_sources": observer_hits,
        "mutation_observer_count": len(observer_hits),
        "app_nap_blocker_hits": blocker_hits,
        "app_nap_blocker_count": len(blocker_hits),
        "plist_disables_app_nap": plist_disables_app_nap,
        "app_nap_ready": not blocker_hits and not timer_hits,
        "sync_main_thread_db_mutations": sync_db_hits,
        "sync_main_thread_file_io_hits": sync_file_hits,
        "main_thread_sync_io_total_hits": len(sync_db_hits) + len(sync_file_hits),
    }


def _run_cli(
    cli_bin: Path,
    args: list[str],
    *,
    db_path: Path,
    stdin_text: str | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 90.0,
) -> tuple[subprocess.CompletedProcess[str], float]:
    env = {**os.environ, "IELTS_DB_PATH": str(db_path), **(extra_env or {})}
    t0 = time.perf_counter()
    proc = _run([str(cli_bin), *args], input_text=stdin_text, env=env, cwd=REPO_ROOT, timeout=timeout)
    return proc, (time.perf_counter() - t0) * 1000.0


def benchmark_cli_and_data(
    *,
    cli_bin: Path,
    db_path: Path,
    iterations: int,
    cli_launch_trials: int,
    premain_dylib: Path | None = None,
    include_obs_workloads: bool = False,
    work_dir: Path | None = None,
) -> dict[str, Any]:

    def _measure_cli(
        args: list[str], trials: int, *, stdin_text: str | None = None, strict: bool = False
    ) -> list[float]:
        samples: list[float] = []
        for _ in range(trials):
            proc, ms = _run_cli(cli_bin, args, db_path=db_path, stdin_text=stdin_text)
            if proc.returncode == 0:
                samples.append(ms)
            elif strict:
                raise RuntimeError(f"ielts-cli {' '.join(args)} failed: {proc.stderr}")
        return samples

    db_stats_args = ["db-stats", "--db", str(db_path)]
    cli_launch_times_ms = _measure_cli(db_stats_args, cli_launch_trials, strict=True)

    probe_env: dict[str, str] = {"DYLD_PRINT_STATISTICS": "1"}
    if premain_dylib and premain_dylib.is_file():
        probe_env["DYLD_INSERT_LIBRARIES"] = str(premain_dylib)
        _run_cli(cli_bin, db_stats_args, db_path=db_path, extra_env=probe_env)
    probe_proc, _ = _run_cli(cli_bin, db_stats_args, db_path=db_path, extra_env=probe_env)
    cli_dyld_stats = parse_dyld_statistics(probe_proc.stderr) if probe_proc.returncode == 0 else None

    bench_proc, bench_wall_ms = _run_cli(
        cli_bin, ["bench", "--db", str(db_path), "--iterations", str(iterations)], db_path=db_path, timeout=120.0
    )
    if bench_proc.returncode != 0:
        raise RuntimeError(f"ielts-cli bench failed (rc={bench_proc.returncode}):\n{bench_proc.stderr}")
    bench_payload = json.loads(bench_proc.stdout)

    feature_trials = max(3, min(7, cli_launch_trials + 2))
    synthetic_bilingual_def = (
        "give | BrE /ɡɪv/, AmE /ɡɪv/ | "
        "A. transitive verb ① 给；交给；赠送 ▸ to give sb sth 给某人某物 "
        "② 举办；举行 ▸ to give a lecture 发表演讲 "
        "B. intransitive verb ① 弯曲；坍塌 "
        + ("▸ sample usage sentence illustrating idiomatic context and nuances. " * 40)
        + "give away transitive verb ① 赠送；分发 ② 泄露秘密 "
        "give in intransitive verb ① 屈服；让步 "
        "give up | BrE /ɡɪv ʌp/, AmE /ɡɪv ʌp/ | "
        "A. transitive verb ① 放弃；戒除 ▸ She gave up smoking last year. "
        "B. intransitive verb ① 认输；投降 "
        "give way intransitive verb ① 让路；倒塌"
    )
    dict_req = json.dumps(
        {"definition": synthetic_bilingual_def, "queried_term": "give up", "accent": "british"}, ensure_ascii=False
    )
    listening_fixture = FIXTURES_DIR / "koolearn_listening_capture.json"
    capture_parse_ms = (
        _measure_cli(["parse-capture"], feature_trials, stdin_text=listening_fixture.read_text(encoding="utf-8"))
        if listening_fixture.is_file()
        else []
    )

    feature_workloads: dict[str, Any] = {
        "clip_list_priority_filter": summarize_samples(
            _measure_cli(
                [
                    "clip-list",
                    "--db",
                    str(db_path),
                    "--mastered",
                    "unmastered",
                    "--priority",
                    "high",
                    "--sort",
                    "priority_first",
                ],
                feature_trials,
            )
        ),
        "review_switcher_writing": summarize_samples(
            _measure_cli(["review-switcher-inspect", "--db", str(db_path), "--segment", "writing"], feature_trials)
        ),
        "dictionary_parse_phrasal": summarize_samples(
            _measure_cli(["dictionary-parse"], feature_trials, stdin_text=dict_req)
        ),
        "capture_parse_listening": summarize_samples(capture_parse_ms),
        "capture_richness_lookup": summarize_samples(
            _measure_cli(
                ["capture-richness"], feature_trials, stdin_text=json.dumps({"fingerprint": "bench-listening-1"})
            )
        ),
    }

    if include_obs_workloads:
        feature_workloads["obs_slo"] = summarize_samples(
            _measure_cli(["obs-slo", "--db", str(db_path)], feature_trials)
        )
        feature_workloads["obs_summary"] = summarize_samples(
            _measure_cli(["obs-summary", "--db", str(db_path)], feature_trials)
        )
        prune_samples: list[float] = []
        prune_root = work_dir if work_dir is not None else db_path.parent
        for idx in range(feature_trials):
            prune_copy = prune_root / f"obs_prune_trial_{idx}.db"
            for suffix in ("", "-wal", "-shm"):
                Path(f"{prune_copy}{suffix}").unlink(missing_ok=True)
            shutil.copy2(db_path, prune_copy)
            proc, ms = _run_cli(cli_bin, ["obs-prune", "--db", str(prune_copy)], db_path=prune_copy)
            if proc.returncode == 0:
                prune_samples.append(ms)
            for suffix in ("", "-wal", "-shm"):
                Path(f"{prune_copy}{suffix}").unlink(missing_ok=True)
        feature_workloads["obs_prune"] = summarize_samples(prune_samples)

    return {
        "cli_cold_invoke": summarize_samples(cli_launch_times_ms),
        "cli_dyld_stats": cli_dyld_stats,
        "bench_wall_ms": round(bench_wall_ms, 2),
        "bench": bench_payload,
        "feature_workloads_ms": feature_workloads,
    }


def benchmark_sqlite_disk_and_wal(work_dir: Path, source_scaled_db: Path) -> dict[str, Any]:
    write_db = work_dir / "wal_write_bench.db"
    shutil.copy2(source_scaled_db, write_db)
    for suffix in ("-wal", "-shm"):
        side = Path(f"{source_scaled_db}{suffix}")
        if side.is_file():
            shutil.copy2(side, Path(f"{write_db}{suffix}"))

    clip_sql = (
        "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, meaning, skill, source_test, priority) "
        "VALUES (?, ?, 0, ?, ?, ?, ?, ?);"
    )
    with closing(sqlite3.connect(str(write_db), timeout=10.0)) as conn:
        for pragma in (
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA temp_store = MEMORY;",
            "PRAGMA cache_size = -4096;",
            "PRAGMA wal_checkpoint(TRUNCATE);",
        ):
            conn.execute(pragma)

        page_size = int(conn.execute("PRAGMA page_size;").fetchone()[0])
        wal_path = Path(f"{write_db}-wal")
        wal_before = wal_path.stat().st_size if wal_path.is_file() else 0

        for i in range(5):
            conn.execute(
                clip_sql,
                (
                    f"warmup_term_{i}",
                    f"warmup_term_{i} in context.",
                    10,
                    "warmup",
                    "reading",
                    "剑16 Test 1 Passage 1",
                    2,
                ),
            )
            conn.commit()

        clip_insert_us: list[float] = []
        for i in range(40):
            t0 = time.perf_counter_ns()
            conn.execute(
                clip_sql,
                (
                    f"wal_clip_{i:03d}",
                    f"wal_clip_{i:03d} sentence for disk write latency.",
                    12,
                    "bench",
                    "listening",
                    "剑16 Test 1 Part 1",
                    3,
                ),
            )
            conn.commit()
            clip_insert_us.append((time.perf_counter_ns() - t0) / 1000.0)

        batch40_us: list[float] = []
        for b in range(10):
            t0 = time.perf_counter_ns()
            conn.execute("BEGIN IMMEDIATE;")
            log_id = int(
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint) "
                    "VALUES ('2026-12-01', 'listening', ?, 32, 7.5, ?);",
                    (f"剑19 Test {(b % 4) + 1}", f"wal-batch-{b}"),
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, correct_answer, is_correct, is_guessed, auto_error_type) "
                "VALUES (?, ?, ?, 'gap_fill', ?, 'ok', 'ok', 1, 0, '');",
                [(log_id, q, ((q - 1) // 10) + 1, f"Q{q} stem") for q in range(1, 41)],
            )
            conn.commit()
            batch40_us.append((time.perf_counter_ns() - t0) / 1000.0)

        wal_after = wal_path.stat().st_size if wal_path.is_file() else 0
        wal_delta = max(0, wal_after - wal_before)
        return {
            "page_size_bytes": page_size,
            "clip_insert_warm_us": summarize_samples(clip_insert_us),
            "batch_40q_tx_warm_us": summarize_samples(batch40_us),
            "wal_bytes_before": wal_before,
            "wal_bytes_after": wal_after,
            "wal_bytes_churn": wal_delta,
            "wal_pages_estimated": int(wal_delta // max(1, page_size)),
            "integrity_ok": str(conn.execute("PRAGMA integrity_check;").fetchone()[0]).lower() == "ok",
            "foreign_key_ok": len(conn.execute("PRAGMA foreign_key_check;").fetchall()) == 0,
        }


def _group_deltas(
    group_t0: dict[int, tuple[str, ProcessSample]],
    group_t1: dict[int, tuple[str, ProcessSample]],
) -> tuple[float, int, int, int, int]:
    cpu_ns, wkups, energy_nj, log_w, phys_w = 0.0, 0, 0, 0, 0
    for pid, (_, s1) in group_t1.items():
        s0 = group_t0[pid][1] if pid in group_t0 else None
        cpu_ns += max(0.0, s1.total_cpu_ns - s0.total_cpu_ns) if s0 else s1.total_cpu_ns
        wkups += max(0, s1.pkg_idle_wakeups - s0.pkg_idle_wakeups) if s0 else s1.pkg_idle_wakeups
        energy_nj += max(0, s1.total_energy_nj - s0.total_energy_nj) if s0 else s1.total_energy_nj
        log_w += max(0, s1.logical_writes_bytes - s0.logical_writes_bytes) if s0 else s1.logical_writes_bytes
        phys_w += max(0, s1.diskio_bytes_written - s0.diskio_bytes_written) if s0 else s1.diskio_bytes_written
    return cpu_ns, wkups, energy_nj, log_w, phys_w


def _parse_sample_file(path: Path, default: Any) -> Any:
    return parse_sample_output(path.read_text(encoding="utf-8", errors="replace")) if path.is_file() else default


def _wait_bg_sampler(proc: subprocess.Popen[Any] | None) -> None:
    if proc is None:
        return
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        terminate_process(proc, timeout=2.0)


def _spawn_sample_bg(pid: int, duration_s: int, out_path: Path) -> subprocess.Popen[Any] | None:
    if not Path("/usr/bin/sample").is_file():
        return None
    return subprocess.Popen(
        ["/usr/bin/sample", str(pid), str(duration_s), "1", "-file", str(out_path)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def _sample_idle_window(
    proc: subprocess.Popen[Any],
    telemetry: DarwinTelemetry,
    *,
    preexisting_webkit_pids: set[int],
    idle_window_s: float,
    sample_out_path: Path,
    capture_sample: bool,
) -> dict[str, Any]:
    time.sleep(1.5)
    group_t0 = telemetry.sample_process_group(proc.pid, preexisting_webkit_pids=preexisting_webkit_pids)
    main_t0 = telemetry.sample_pid(proc.pid)
    t_start = time.monotonic()
    sampler = _spawn_sample_bg(proc.pid, 1, sample_out_path) if capture_sample else None
    try:
        time.sleep(idle_window_s)
    finally:
        _wait_bg_sampler(sampler)

    dt = max(0.01, time.monotonic() - t_start)
    group_t1 = telemetry.sample_process_group(proc.pid, preexisting_webkit_pids=preexisting_webkit_pids)
    main_t1 = telemetry.sample_pid(proc.pid)
    if main_t0 is None or main_t1 is None:
        return {}

    m_cpu, m_pkg, m_energy, _, _ = _group_deltas({proc.pid: ("main", main_t0)}, {proc.pid: ("main", main_t1)})
    m_int = max(0, main_t1.interrupt_wakeups - main_t0.interrupt_wakeups)
    agg_cpu, agg_wkups, agg_energy, agg_log_w, agg_phys_w = _group_deltas(group_t0, group_t1)
    webkit_count = sum(1 for pid, (comm, _) in group_t1.items() if pid != proc.pid and "webkit" in comm.lower())
    return {
        "dashboard_idle_main_phys_footprint_mb": _mb(main_t1.phys_footprint_bytes),
        "dashboard_idle_group_phys_footprint_mb": _mb(sum(s.phys_footprint_bytes for _, s in group_t1.values())),
        "dashboard_peak_phys_footprint_mb": _mb(main_t1.peak_footprint_bytes),
        "dashboard_webkit_helper_count": webkit_count,
        "dashboard_idle_main_cpu_pct": round((m_cpu / 1e9) / dt * 100.0, 3),
        "dashboard_idle_group_cpu_pct": round((agg_cpu / 1e9) / dt * 100.0, 3),
        "dashboard_idle_main_threads": main_t1.thread_count,
        "dashboard_idle_group_threads": sum(s.thread_count for _, s in group_t1.values()),
        "dashboard_idle_main_wakeups_per_s": round(m_pkg / dt, 3),
        "dashboard_idle_group_wakeups_per_s": round(agg_wkups / dt, 3),
        "dashboard_idle_interrupt_wakeups_per_s": round(m_int / dt, 3),
        "dashboard_idle_main_power_mw": round((m_energy / 1e6) / dt, 3),
        "dashboard_idle_group_power_mw": round((agg_energy / 1e6) / dt, 3),
        "dashboard_idle_logical_writes_kb": _kb(agg_log_w),
        "dashboard_idle_physical_writes_kb": _kb(agg_phys_w),
        "projected_24h_idle_logical_writes_mb": round((agg_log_w / dt) * 86400.0 / (1024.0**2), 3),
    }


_QOS_FIELDS: tuple[tuple[str, str], ...] = (
    ("user_interactive_ms", "qos_user_interactive_ns"),
    ("user_initiated_ms", "qos_user_initiated_ns"),
    ("default_ms", "qos_default_ns"),
    ("utility_ms", "qos_utility_ns"),
    ("background_ms", "qos_background_ns"),
    ("maintenance_ms", "qos_maintenance_ns"),
)


def benchmark_gui_launch_idle_and_sweep(
    *,
    app_bin: Path,
    db_path: Path,
    work_dir: Path,
    telemetry: DarwinTelemetry,
    window_probe_bin: Path | None,
    premain_dylib: Path | None,
    mode: str,
    skip_practice: bool,
    skip_leaks: bool,
) -> dict[str, Any]:
    is_full = mode == "full"
    launch_trials = 3 if is_full else 1
    idle_window_s = 5.0 if is_full else 1.5
    tti_trials = 2 if is_full else 1
    warm_resume_trials = 2 if is_full else 1
    sweep_cycles = 2 if is_full else 1
    effective_skip_leaks = skip_leaks or (not is_full)
    sweep_scenes = (
        [
            "dashboard",
            "review-listening",
            "review-reading",
            "review-writing",
            "review-speaking",
            "clips",
            "clips-sprint",
            "settings",
        ]
        if is_full
        else ["dashboard", "review-listening", "clips", "settings"]
    )

    def _base_app_env(extra: dict[str, str] | None = None) -> dict[str, str]:
        env = strip_stale_app_env()
        return {
            **env,
            "IELTS_DB_PATH": str(db_path),
            "IELTS_APPEARANCE": "light",
            "IELTS_CAPTURE_SIZE": "1280x820",
            **(extra or {}),
        }

    def _spawn_app(env: dict[str, str], *, capture_output: bool = False) -> subprocess.Popen[Any]:
        stream = subprocess.PIPE if capture_output else subprocess.DEVNULL
        return subprocess.Popen(
            [str(app_bin)], env=env, cwd=str(REPO_ROOT), stdout=stream, stderr=stream, text=capture_output
        )

    def _wait_window(pid: int, timeout_ms: int) -> bool:
        if window_probe_bin is None:
            time.sleep(0.8)
            return True
        return (
            _run(
                [str(window_probe_bin), "wait", str(pid), str(timeout_ms)], timeout=timeout_ms / 1000.0 + 3.0
            ).returncode
            == 0
        )

    first_window_ms, launch_cpu_ms, warm_resume_ms, warm_resume_cpu_ms = [], [], [], []
    idle_metrics: dict[str, Any] = {}
    leaks_info: dict[str, Any] = {"checked": False, "leaks_count": None}

    for trial in range(launch_trials):
        pre_wk_dash = set(telemetry.discover_webkit_pids().keys())
        t_spawn = time.perf_counter()
        proc = _spawn_app(_base_app_env({"IELTS_INITIAL_TAB": "dashboard"}))
        try:
            win_appeared = _wait_window(proc.pid, 15000) and proc.poll() is None
            if win_appeared and window_probe_bin is not None:
                first_window_ms.append((time.perf_counter() - t_spawn) * 1000.0)
            time.sleep(0.5)
            if (post_launch := telemetry.sample_pid(proc.pid)) is not None:
                launch_cpu_ms.append(_ms(post_launch.total_cpu_ns, 6))

            if trial == launch_trials - 1 and win_appeared and proc.poll() is None:
                idle_metrics = _sample_idle_window(
                    proc,
                    telemetry,
                    preexisting_webkit_pids=pre_wk_dash,
                    idle_window_s=idle_window_s,
                    sample_out_path=work_dir / "dashboard_idle.sample.txt",
                    capture_sample=(mode == "full"),
                )
                if window_probe_bin is not None and proc.poll() is None:
                    for _ in range(warm_resume_trials):
                        if _run([str(window_probe_bin), "hide", str(proc.pid)], timeout=8).returncode != 0:
                            break
                        time.sleep(0.35)
                        s_before = telemetry.sample_pid(proc.pid)
                        u_res = _run([str(window_probe_bin), "unhide", str(proc.pid)], timeout=8)
                        time.sleep(0.15)
                        s_after = telemetry.sample_pid(proc.pid)
                        if u_res.returncode == 0:
                            try:
                                if "elapsed_ms" in (u_data := json.loads(u_res.stdout.strip())):
                                    warm_resume_ms.append(float(u_data["elapsed_ms"]))
                            except Exception:
                                pass
                            if s_before and s_after:
                                warm_resume_cpu_ms.append(
                                    max(0.0, (s_after.total_cpu_ns - s_before.total_cpu_ns) / 1e6)
                                )

                if not effective_skip_leaks and Path("/usr/bin/leaks").is_file() and proc.poll() is None:
                    try:
                        lk = _run(["/usr/bin/leaks", "--quiet", str(proc.pid)], timeout=20)
                        combined = f"{lk.stdout or ''}\n{lk.stderr or ''}"
                        if m_lk := re.search(r"(\d+)\s+leaks?\s+for\s+\d+\s+total\s+leaked\s+bytes", combined):
                            leaks_info = {"checked": True, "leaks_count": int(m_lk.group(1))}
                        elif lk.returncode == 0:
                            leaks_info = {"checked": True, "leaks_count": 0}
                        else:
                            leaks_info = {"checked": False, "leaks_count": None, "note": combined.strip()[-180:]}
                    except Exception as exc:
                        leaks_info = {"checked": False, "leaks_count": None, "note": str(exc)}
        finally:
            terminate_process(proc)

    dyld_stats: dict[str, float] | None = None
    premain_env = _base_app_env({"IELTS_INITIAL_TAB": "dashboard", "DYLD_PRINT_STATISTICS": "1"})
    if premain_dylib and premain_dylib.is_file():
        premain_env["DYLD_INSERT_LIBRARIES"] = str(premain_dylib)
    pm_proc = _spawn_app(premain_env, capture_output=True)
    try:
        if window_probe_bin is not None:
            _wait_window(pm_proc.pid, 8000)
        else:
            time.sleep(0.5)
    finally:
        terminate_process(pm_proc)
        try:
            _, pm_stderr = pm_proc.communicate(timeout=2)
            dyld_stats = parse_dyld_statistics(pm_stderr)
        except Exception:
            pass

    tti_gross_ms: list[float] = []
    for t_idx in range(tti_trials):
        tti_dir = work_dir / f"tti_run_{t_idx}"
        tti_dir.mkdir(parents=True, exist_ok=True)
        t0 = time.perf_counter()
        tti_env = _base_app_env({"IELTS_CAPTURE_DIR": str(tti_dir), "IELTS_CAPTURE_SCENES": "dashboard"})
        if (
            _run([str(app_bin)], env=tti_env, cwd=REPO_ROOT, timeout=30).returncode == 0
            and (tti_dir / "dashboard.png").is_file()
        ):
            tti_gross_ms.append((time.perf_counter() - t0) * 1000.0)
    tti_net_ms = [max(1.0, v - 830.0) for v in tti_gross_ms]

    sweep_dir = work_dir / "view_sweep"
    sweep_dir.mkdir(parents=True, exist_ok=True)
    t_sweep_start = time.perf_counter()
    sweep_proc = _spawn_app(
        _base_app_env(
            {"IELTS_CAPTURE_DIR": str(sweep_dir), "IELTS_CAPTURE_SCENES": ",".join(sweep_scenes * sweep_cycles)}
        )
    )
    sweep_sample_path = work_dir / "active_sweep.sample.txt"
    sweep_sampler: subprocess.Popen[Any] | None = None
    last_sample: ProcessSample | None = None
    footprint_timeline: list[tuple[float, float]] = []
    try:
        sample_started, deadline = False, time.monotonic() + 90.0
        while time.monotonic() < deadline and sweep_proc.poll() is None:
            if (s := telemetry.sample_pid(sweep_proc.pid)) is not None:
                last_sample = s
                elapsed = time.perf_counter() - t_sweep_start
                footprint_timeline.append((elapsed, s.phys_footprint_bytes / (1024**2)))
                if not sample_started and elapsed >= 0.8:
                    sample_started = True
                    sweep_sampler = _spawn_sample_bg(sweep_proc.pid, 2 if mode == "full" else 1, sweep_sample_path)
            time.sleep(0.1)
        sweep_exit_ok = sweep_proc.poll() == 0
    finally:
        _wait_bg_sampler(sweep_sampler)
        terminate_process(sweep_proc)

    sweep_wall_ms = (time.perf_counter() - t_sweep_start) * 1000.0
    sweep_cpu_ms = _ms(last_sample.total_cpu_ns) if last_sample else 0.0
    sweep_qos_ms = {k: _ms(getattr(last_sample, attr)) for k, attr in _QOS_FIELDS} if last_sample else {}
    cycle_end_mb = (
        [round(footprint_timeline[len(footprint_timeline) // 2][1], 2), round(footprint_timeline[-1][1], 2)]
        if len(footprint_timeline) >= 4
        else []
    )

    practice_metrics: dict[str, Any] = {"measured": False}
    if not skip_practice:
        pre_wk_practice = set(telemetry.discover_webkit_pids().keys())
        p_proc = _spawn_app(_base_app_env({"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1"}))
        try:
            if window_probe_bin is not None:
                _wait_window(p_proc.pid, 12000)
            time.sleep(2.8 if is_full else 1.5)
            if p_proc.poll() is None:
                pg = telemetry.sample_process_group(p_proc.pid, preexisting_webkit_pids=pre_wk_practice)
                main_s = pg[p_proc.pid][1] if p_proc.pid in pg else telemetry.sample_pid(p_proc.pid)
                helpers = [
                    {
                        "pid": pid,
                        "comm": Path(comm).name,
                        "phys_footprint_mb": _mb(s.phys_footprint_bytes),
                        "threads": s.thread_count,
                    }
                    for pid, (comm, s) in pg.items()
                    if pid != p_proc.pid
                ]
                practice_metrics = {
                    "measured": True,
                    "main_phys_footprint_mb": _mb(main_s.phys_footprint_bytes) if main_s else None,
                    "group_phys_footprint_mb": _mb(sum(s.phys_footprint_bytes for _, s in pg.values())),
                    "group_peak_footprint_mb": _mb(sum(s.peak_footprint_bytes for _, s in pg.values())),
                    "group_process_count": len(pg),
                    "helper_process_count": len(helpers),
                    "helpers": helpers,
                }
        finally:
            terminate_process(p_proc)

    cold_first_ms = first_window_ms[0] if first_window_ms else None
    warm_launches = first_window_ms[1:] if len(first_window_ms) > 1 else first_window_ms
    return {
        "launch": {
            "cold_first_window_ms": round(cold_first_ms, 2) if cold_first_ms is not None else None,
            "first_window_ms": summarize_samples(first_window_ms),
            "warm_restart_ms": summarize_samples(warm_launches),
            "launch_cpu_ms": summarize_samples(launch_cpu_ms),
            "dyld_pre_main": dyld_stats,
            "dashboard_tti_gross_ms": summarize_samples(tti_gross_ms),
            "dashboard_tti_net_ms": summarize_samples(tti_net_ms),
            "warm_resume_hide_unhide_ms": summarize_samples(warm_resume_ms),
            "warm_resume_cpu_burst_ms": summarize_samples(warm_resume_cpu_ms),
        },
        "idle": idle_metrics,
        "sweep": {
            "scenes_per_cycle": sweep_scenes,
            "cycles": sweep_cycles,
            "exit_ok": sweep_exit_ok,
            "wall_ms": round(sweep_wall_ms, 2),
            "cpu_ms": sweep_cpu_ms,
            "active_cpu_pct": round((sweep_cpu_ms / max(1.0, sweep_wall_ms)) * 100.0, 2),
            "energy_mj": _ms(last_sample.total_energy_nj) if last_sample else 0.0,
            "peak_phys_footprint_mb": _mb(last_sample.peak_footprint_bytes) if last_sample else 0.0,
            "cycle_end_footprint_mb": cycle_end_mb,
            "memory_growth_mb_per_cycle": round(cycle_end_mb[-1] - cycle_end_mb[0], 2)
            if len(cycle_end_mb) >= 2
            else 0.0,
            "logical_writes_kb": _kb(last_sample.logical_writes_bytes) if last_sample else 0.0,
            "physical_writes_kb": _kb(last_sample.diskio_bytes_written) if last_sample else 0.0,
            "qos_cpu_breakdown": sweep_qos_ms,
            "sample_profile": _parse_sample_file(sweep_sample_path, {}),
        },
        "practice": practice_metrics,
        "leaks": leaks_info,
    }


def benchmark_stability_stress(*, cli_bin: Path, db_path: Path, iterations: int) -> dict[str, Any]:
    cmds = (
        ["dashboard-snapshot"],
        ["clip-list", "--db", str(db_path), "--mastered", "all", "--sort", "priority_first"],
        ["review-switcher-inspect", "--db", str(db_path), "--segment", "reading"],
        ["db-stats", "--db", str(db_path)],
    )
    failures: list[str] = []
    t0 = time.perf_counter()
    for i in range(iterations):
        proc, _ = _run_cli(cli_bin, cmds[i % len(cmds)], db_path=db_path, timeout=20.0)
        if proc.returncode != 0:
            failures.append(f"iter={i} rc={proc.returncode} err={proc.stderr.strip()[:120]}")
    return {
        "iterations": iterations,
        "failures": len(failures),
        "failure_details": failures[:5],
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
        "crash_hang_free": not failures,
    }


def extract_flat_metrics(report: dict[str, Any]) -> dict[str, dict[str, Any]]:
    m: dict[str, dict[str, Any]] = {}
    dims = report["dimensions"]
    launch, ui = dims.get("launch", {}), dims.get("ui_responsiveness", {})
    cli_b, fw, sweep = (
        ui.get("cli_benchmarks", {}),
        ui.get("feature_workloads_ms", {}),
        ui.get("active_view_sweep") or {},
    )
    ec = cli_b.get("error_classifier_batch") or {}
    mem, cpu, energy = dims.get("memory", {}), dims.get("cpu_concurrency", {}), dims.get("energy_thermal", {})
    disk, stab = dims.get("disk_io_footprint", {}), dims.get("stability", {})
    wal = disk.get("sqlite_wal") or {}

    ui_specs: list[tuple[Any, ...]] = []
    for b_key, b_label in (
        ("dashboard_snapshot", "Dashboard Snapshot"),
        ("study_clips_query", "Study Clips Query"),
        ("objective_set_assemble", "Objective Set Assemble"),
        ("writing_inline_diff", "Writing Inline Diff"),
    ):
        entry = cli_b.get(b_key) or {}
        ui_specs += [
            (f"ui.{b_key}_cold_us", entry.get("cold_us"), "us", f"{b_label} Cold"),
            (f"ui.{b_key}_hot_us", entry.get("hot_us"), "us", f"{b_label} Hot"),
            (f"ui.{b_key}_speedup_x", entry.get("speedup_x"), "x", f"{b_label} Cache Speedup", HIGHER_IS_BETTER),
        ]
    ui_specs += [
        ("ui.error_classifier_batch_us", ec.get("cold_us"), "us", "Error Classifier (1k batch)"),
        ("ui.error_classifier_ops_s", ec.get("ops_per_sec"), "ops/s", "Error Classifier Throughput", HIGHER_IS_BETTER),
        *(
            (f"ui.{k}_ms", (fw.get(k) or {}).get("median"), "ms", lbl)
            for k, lbl in (
                ("clip_list_priority_filter", "Clip List Priority Filter/Sort"),
                ("review_switcher_writing", "Writing Switcher + Clips Match"),
                ("dictionary_parse_phrasal", "Local Dictionary Phrasal Parse"),
                ("capture_parse_listening", "Koolearn Listening Parse"),
                ("capture_richness_lookup", "Persisted Capture Richness"),
                ("obs_slo", "Observability SLO Evaluation"),
                ("obs_summary", "Observability Summary Query"),
                ("obs_prune", "Observability Prune Maintenance"),
            )
        ),
        ("ui.view_sweep_wall_ms", sweep.get("wall_ms"), "ms", "Multi-View Render Sweep"),
        (
            "ui.main_thread_active_pct",
            (sweep.get("sample_profile") or {}).get("main_thread_active_pct"),
            "%",
            "Sweep Main-Thread Active",
        ),
    ]

    groups: list[tuple[str, list[tuple[Any, ...]]]] = [
        (
            "1. Launch",
            [
                (
                    "launch.cli_cold_invoke_ms",
                    launch.get("cli_cold_invoke_ms", {}).get("median"),
                    "ms",
                    "CLI Cold Invoke (med)",
                ),
                (
                    "launch.cli_pre_main_ms",
                    (launch.get("cli_dyld_stats") or {}).get("total_pre_main_ms"),
                    "ms",
                    "CLI Pre-Main dyld",
                ),
                (
                    "launch.app_cold_first_window_ms",
                    launch.get("app_cold_first_window_ms"),
                    "ms",
                    "App Cold -> 1st Window",
                ),
                (
                    "launch.app_first_window_median_ms",
                    (launch.get("app_first_window_ms") or {}).get("median"),
                    "ms",
                    "App 1st Window (med)",
                ),
                (
                    "launch.app_warm_restart_ms",
                    (launch.get("app_warm_restart_ms") or {}).get("median"),
                    "ms",
                    "App Warm Restart (med)",
                ),
                (
                    "launch.app_dashboard_tti_net_ms",
                    (launch.get("app_dashboard_tti_net_ms") or {}).get("median"),
                    "ms",
                    "Dashboard TTI Net (med)",
                ),
                (
                    "launch.app_warm_resume_ms",
                    (launch.get("app_warm_resume_hide_unhide_ms") or {}).get("median"),
                    "ms",
                    "Warm Hide->Show Resume",
                ),
                (
                    "launch.app_launch_cpu_ms",
                    (launch.get("app_launch_cpu_ms") or {}).get("median"),
                    "ms",
                    "App Launch CPU Burst",
                ),
                (
                    "launch.app_pre_main_ms",
                    (launch.get("app_dyld_pre_main") or {}).get("total_pre_main_ms"),
                    "ms",
                    "App Pre-Main dyld",
                ),
            ],
        ),
        ("2. UI Resp", ui_specs),
        (
            "3. Memory",
            [
                (
                    "memory.dashboard_idle_main_mb",
                    mem.get("dashboard_idle_main_phys_footprint_mb"),
                    "MB",
                    "Dashboard Idle Footprint (main)",
                ),
                (
                    "memory.dashboard_idle_group_mb",
                    mem.get("dashboard_idle_group_phys_footprint_mb"),
                    "MB",
                    "Dashboard Idle Footprint (group)",
                ),
                (
                    "memory.dashboard_peak_mb",
                    mem.get("dashboard_peak_phys_footprint_mb"),
                    "MB",
                    "Dashboard Peak Footprint",
                ),
                (
                    "memory.practice_group_mb",
                    (mem.get("practice_process_group") or {}).get("group_phys_footprint_mb"),
                    "MB",
                    "Practice Group Footprint",
                ),
                ("memory.sweep_peak_mb", mem.get("sweep_peak_phys_footprint_mb"), "MB", "Multi-View Sweep Peak"),
                (
                    "memory.growth_mb_per_cycle",
                    mem.get("memory_growth_mb_per_cycle"),
                    "MB",
                    "Sweep Memory Growth / Cycle",
                ),
                (
                    "memory.leaks_count",
                    (mem.get("leaks") or {}).get("leaks_count"),
                    "leaks",
                    "Detected Leaks (`leaks`)",
                ),
            ],
        ),
        (
            "4. CPU",
            [
                (
                    "cpu.dashboard_idle_main_pct",
                    cpu.get("dashboard_idle_main_cpu_pct"),
                    "%",
                    "Dashboard Idle CPU (main)",
                ),
                (
                    "cpu.dashboard_idle_group_pct",
                    cpu.get("dashboard_idle_group_cpu_pct"),
                    "%",
                    "Dashboard Idle CPU (group)",
                ),
                (
                    "cpu.dashboard_idle_threads",
                    cpu.get("dashboard_idle_main_threads"),
                    "threads",
                    "Dashboard Idle Threads",
                ),
                ("cpu.active_sweep_cpu_ms", cpu.get("active_sweep_cpu_ms"), "ms", "Active Sweep CPU Time"),
                (
                    "cpu.concurrent_rw_ops_s",
                    cpu.get("concurrent_rw_ops_per_sec"),
                    "ops/s",
                    "4R+1W Parallel Throughput",
                    HIGHER_IS_BETTER,
                ),
                (
                    "cpu.concurrent_rw_busy_errors",
                    cpu.get("concurrent_rw_busy_errors"),
                    "errs",
                    "4R+1W SQLITE_BUSY Errors",
                ),
            ],
        ),
        (
            "5. Energy",
            [
                (
                    "energy.idle_wakeups_per_s",
                    energy.get("dashboard_idle_group_wakeups_per_s"),
                    "wkups/s",
                    "Dashboard Idle Wakeups/s",
                ),
                ("energy.idle_power_mw", energy.get("dashboard_idle_group_power_mw"), "mW", "Dashboard Idle HW Power"),
                ("energy.active_sweep_mj", energy.get("active_sweep_energy_mj"), "mJ", "Active Sweep HW Energy"),
                (
                    "energy.repeating_timer_sources",
                    energy.get("repeating_timer_count"),
                    "count",
                    "Repeating Timer Sources",
                ),
                (
                    "energy.mutation_observer_sources",
                    energy.get("mutation_observer_count"),
                    "count",
                    "WebKit MutationObservers",
                ),
                ("energy.app_nap_blockers", energy.get("app_nap_blocker_count"), "count", "App Nap Blockers"),
            ],
        ),
        (
            "6. Disk/IO",
            [
                (
                    "disk.idle_logical_writes_kb",
                    disk.get("dashboard_idle_logical_writes_kb"),
                    "KB",
                    "Idle Logical Writes",
                ),
                (
                    "disk.projected_24h_idle_writes_mb",
                    disk.get("projected_24h_idle_logical_writes_mb"),
                    "MB/24h",
                    "Projected 24h Idle Writes",
                ),
                (
                    "disk.sweep_logical_writes_kb",
                    disk.get("active_sweep_logical_writes_kb"),
                    "KB",
                    "Active Sweep Logical Writes",
                ),
                (
                    "disk.sqlite_clip_insert_warm_us",
                    wal.get("clip_insert_warm_us", {}).get("median"),
                    "us",
                    "SQLite Clip Insert (warm)",
                ),
                (
                    "disk.sqlite_40q_tx_warm_us",
                    wal.get("batch_40q_tx_warm_us", {}).get("median"),
                    "us",
                    "SQLite 40-Q Batch TX (warm)",
                ),
                ("disk.sqlite_wal_churn_kb", _kb(wal.get("wal_bytes_churn", 0)), "KB", "SQLite WAL Write Churn"),
                (
                    "disk.main_thread_sync_io_hits",
                    disk.get("main_thread_sync_io_total_hits"),
                    "hits",
                    "Main-Thread Sync I/O Audit",
                ),
                ("disk.app_bundle_size_mb", disk.get("app_bundle_size_mb"), "MB", "App Bundle Size (.app)"),
                ("disk.app_executable_size_mb", disk.get("app_executable_size_mb"), "MB", "App Mach-O Executable"),
                ("disk.cli_executable_size_mb", disk.get("cli_executable_size_mb"), "MB", "CLI Mach-O Executable"),
                ("disk.scaled_db_size_mb", disk.get("scaled_db_size_mb"), "MB", "Scaled Benchmark DB Size"),
            ],
        ),
        (
            "7. Stability",
            [
                ("stability.stress_failures", stab.get("stress_loop_failures"), "fails", "Stress Loop Failures"),
                ("stability.stress_elapsed_ms", stab.get("stress_loop_elapsed_ms"), "ms", "Stability Stress Loop Time"),
            ],
        ),
    ]
    for dim, entries in groups:
        for entry in entries:
            key, val, unit, label = entry[:4]
            if val is not None and not (isinstance(val, float) and not math.isfinite(val)):
                direction = entry[4] if len(entry) > 4 else LOWER_IS_BETTER
                m[key] = {
                    "value": round(float(val), 4),
                    "unit": unit,
                    "direction": direction,
                    "dimension": dim,
                    "label": label,
                }
    return m


def compute_comparison(baseline_report: dict[str, Any], current_report: dict[str, Any]) -> list[dict[str, Any]]:
    base_metrics = baseline_report.get("metrics") or extract_flat_metrics(baseline_report)
    curr_metrics = current_report.get("metrics") or extract_flat_metrics(current_report)
    rows: list[dict[str, Any]] = []

    for key in dict.fromkeys([*base_metrics.keys(), *curr_metrics.keys()]):
        b, c = base_metrics.get(key), curr_metrics.get(key)
        if b is None or c is None:
            continue
        bv, cv = float(b["value"]), float(c["value"])
        direction = c.get("direction", b.get("direction", LOWER_IS_BETTER))
        unit = c.get("unit", b.get("unit", ""))
        pct_delta = ((cv - bv) / abs(bv)) * 100.0 if bv != 0.0 else (0.0 if cv == 0.0 else None)

        ratio: float | None = None
        if direction not in (LOWER_IS_BETTER, HIGHER_IS_BETTER):
            ratio_str, status = "—", "INFO"
        elif bv < 0.0 or cv < 0.0:
            diff = cv - bv
            eps = max(1e-6, 0.03 * max(abs(bv), abs(cv)))
            ratio_str = f"{diff:+.2f} {unit}".strip()
            improved = (direction == LOWER_IS_BETTER and diff < 0.0) or (direction == HIGHER_IS_BETTER and diff > 0.0)
            status = "FLAT" if abs(diff) <= eps else ("IMPROVED" if improved else "REGRESSED")
        else:
            num, den = (bv, cv) if direction == LOWER_IS_BETTER else (cv, bv)
            ratio = 1.0 if num == den == 0.0 else (float("inf") if den == 0.0 else num / den)
            if math.isinf(ratio):
                ratio_str, status = "∞x", "IMPROVED"
            elif ratio >= 1.03:
                ratio_str, status = (f"{ratio:.1f}x" if ratio >= 10.0 else f"{ratio:.2f}x"), "IMPROVED"
            else:
                ratio_str, status = f"{ratio:.2f}x", ("REGRESSED" if ratio <= 0.97 else "FLAT")

        rows.append(
            {
                "key": key,
                "dimension": c.get("dimension", b.get("dimension", "")),
                "label": c.get("label", b.get("label", key)),
                "unit": unit,
                "direction": direction,
                "baseline": bv,
                "current": cv,
                "delta_pct": round(pct_delta, 2) if pct_delta is not None else None,
                "speedup_ratio": None if (ratio is None or math.isinf(ratio)) else round(ratio, 3),
                "speedup_display": ratio_str,
                "status": status,
            }
        )
    return rows


def _expand_regression_ignores(raw_ignores: list[str] | None) -> list[str]:
    patterns: list[str] = []
    for item in raw_ignores or []:
        for tok in item.split(","):
            cleaned = tok.strip()
            if cleaned:
                patterns.append(cleaned)
    return list(dict.fromkeys(patterns))


def evaluate_regression_gate(
    comparison: list[dict[str, Any]],
    *,
    enabled: bool = False,
    ignore_patterns: list[str] | None = None,
) -> dict[str, Any]:
    patterns = _expand_regression_ignores(ignore_patterns)
    regressed = [row for row in comparison if row.get("status") == "REGRESSED"]
    blocking: list[str] = []
    ignored: list[str] = []
    for row in regressed:
        key = str(row.get("key", ""))
        if any(key == pat or fnmatch.fnmatchcase(key, pat) for pat in patterns):
            ignored.append(key)
        else:
            blocking.append(key)
    return {
        "enabled": bool(enabled),
        "ignored_patterns": patterns,
        "total_regressed": len(regressed),
        "blocking_regressed_count": len(blocking),
        "ignored_regressed_count": len(ignored),
        "blocking_regressions": blocking,
        "ignored_regressions": ignored,
        "passed": (not enabled) or (len(blocking) == 0),
    }


_LIVE_OBS_COMPARISON_SPECS: tuple[tuple[str, str, str, float, str | None, float, str, str], ...] = (
    ("1. Launch", "launch", "pre_main_ms", 1.0, "launch.app_pre_main_ms", 1.0, "ms", "Cold Launch Pre-Main"),
    ("1. Launch", "launch", "did_finish_launching_ms", 1.0, None, 1.0, "ms", "Cold Launch DidFinishLaunching"),
    (
        "1. Launch",
        "launch",
        "first_frame_ms",
        1.0,
        "launch.app_first_window_median_ms",
        1.0,
        "ms",
        "Cold Launch First Frame / 1st Window",
    ),
    ("1. Launch", "launch", "db_open_ms", 1.0, None, 1.0, "ms", "Cold Launch DB Open"),
    (
        "1. Launch",
        "launch",
        "initial_query_ms",
        1.0,
        "ui.dashboard_snapshot_cold_us",
        1.0 / 1000.0,
        "ms",
        "Cold Launch Initial Query vs Dashboard Cold",
    ),
    ("1. Launch", "launch", "tti_ms", 1.0, "launch.app_dashboard_tti_net_ms", 1.0, "ms", "Cold Launch TTI"),
    ("1. Launch", "launch", "warm_resume_ms", 1.0, "launch.app_warm_resume_ms", 1.0, "ms", "Warm Resume Latency"),
    (
        "3. Memory",
        "memory",
        "phys_footprint_bytes",
        1.0 / (1024.0**2),
        "memory.dashboard_idle_main_mb",
        1.0,
        "MB",
        "Memory Physical Footprint (main)",
    ),
    (
        "3. Memory",
        "memory",
        "peak_footprint_bytes",
        1.0 / (1024.0**2),
        "memory.dashboard_peak_mb",
        1.0,
        "MB",
        "Peak Memory Footprint",
    ),
    ("4. CPU", "cpu", "active_cpu_pct", 1.0, "cpu.dashboard_idle_main_pct", 1.0, "%", "CPU Utilization (main)"),
    ("4. CPU", "cpu", "thread_count", 1.0, "cpu.dashboard_idle_threads", 1.0, "threads", "Thread Count"),
    ("5. Energy", "energy", "idle_wakeups_per_s", 1.0, "energy.idle_wakeups_per_s", 1.0, "wkups/s", "Wakeups / sec"),
    (
        "6. Disk/IO",
        "disk",
        "db_wal_bytes",
        1.0 / (1024.0**2),
        "disk.sqlite_wal_churn_kb",
        1.0 / 1024.0,
        "MB",
        "SQLite WAL Size vs Lab WAL Churn",
    ),
    (
        "6. Disk/IO",
        "disk",
        "db_file_bytes",
        1.0 / (1024.0**2),
        "disk.scaled_db_size_mb",
        1.0,
        "MB",
        "SQLite Main DB File Size",
    ),
    (
        "6. Disk/IO",
        "disk",
        "disk_writes_bytes",
        1.0 / (1024.0**2),
        "disk.idle_logical_writes_kb",
        1.0 / 1024.0,
        "MB",
        "Disk Writes vs Lab Idle Writes",
    ),
    ("7. Fluidity", "fluidity", "hang_ms", 1.0, None, 1.0, "ms", "Main-Thread Hangs"),
)


def read_live_obs_perf_summary(db_path: Path) -> dict[str, Any]:
    resolved = db_path.expanduser().resolve()
    if not resolved.is_file():
        raise FileNotFoundError(f"Live observability SQLite DB not found: {resolved}")

    wal_path = Path(f"{resolved}-wal")
    db_sha_before = sha256_file(resolved)
    wal_sha_before = sha256_file(wal_path)
    ro_uri = f"file:{quote(str(resolved), safe='/')}?mode=ro"

    table_exists = False
    total_samples = 0
    sessions: set[str] = set()
    first_ts: str | None = None
    last_ts: str | None = None
    buckets: dict[tuple[str, str], dict[str, Any]] = {}

    with closing(sqlite3.connect(ro_uri, uri=True, timeout=5.0)) as conn:
        conn.execute("PRAGMA query_only = ON;")
        table_exists = (
            conn.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'obs_perf_samples';").fetchone()
            is not None
        )
        if table_exists:
            cursor = conn.execute(
                "SELECT session_id, ts, sample_kind, metric_name, value, unit "
                "FROM obs_perf_samples ORDER BY ts ASC, id ASC;"
            )
            for session_id, ts, sample_kind, metric_name, raw_val, unit in cursor:
                try:
                    val = float(raw_val)
                except (TypeError, ValueError):
                    continue
                if not math.isfinite(val):
                    continue
                total_samples += 1
                if session_id:
                    sessions.add(str(session_id))
                ts_str = str(ts or "")
                if ts_str:
                    if first_ts is None or ts_str < first_ts:
                        first_ts = ts_str
                    if last_ts is None or ts_str > last_ts:
                        last_ts = ts_str
                key = (str(sample_kind), str(metric_name))
                entry = buckets.get(key)
                if entry is None:
                    entry = {"unit": str(unit or ""), "values": [], "latest": val, "latest_ts": ts_str}
                    buckets[key] = entry
                entry["values"].append(val)
                entry["latest"] = val
                if ts_str:
                    entry["latest_ts"] = ts_str
                if unit:
                    entry["unit"] = str(unit)

    db_sha_after = sha256_file(resolved)
    wal_sha_after = sha256_file(wal_path)
    by_category: dict[str, dict[str, dict[str, Any]]] = {}
    for (kind, metric), entry in sorted(buckets.items()):
        vals = entry["values"]
        by_category.setdefault(kind, {})[metric] = {
            "unit": entry["unit"],
            "count": len(vals),
            "min": round(min(vals), 3),
            "p50": round(percentile(vals, 50), 3),
            "mean": round(statistics.mean(vals), 3),
            "p95": round(percentile(vals, 95), 3),
            "max": round(max(vals), 3),
            "latest": round(entry["latest"], 3),
            "latest_ts": entry["latest_ts"],
        }

    return {
        "db_path": str(resolved),
        "read_only_uri": ro_uri,
        "table_exists": table_exists,
        "db_sha256_before": db_sha_before,
        "db_sha256_after": db_sha_after,
        "db_sha256_untouched": db_sha_before == db_sha_after,
        "wal_sha256_untouched": wal_sha_before == wal_sha_after,
        "total_samples": total_samples,
        "session_count": len(sessions),
        "time_range_utc": {"first_ts": first_ts, "last_ts": last_ts},
        "by_category": by_category,
    }


def build_live_obs_comparison(report: dict[str, Any], live_obs: dict[str, Any]) -> dict[str, Any]:
    metrics = report.get("metrics") or {}
    by_cat = live_obs.get("by_category") or {}
    rows: list[dict[str, Any]] = []

    for dim, live_kind, live_metric, live_scale, lab_key, lab_scale, unit, label in _LIVE_OBS_COMPARISON_SPECS:
        stat = (by_cat.get(live_kind) or {}).get(live_metric)
        if stat is None:
            continue
        lab_entry = metrics.get(lab_key) if lab_key else None
        lab_val = (
            round(float(lab_entry["value"]) * lab_scale, 3)
            if (lab_entry and lab_entry.get("value") is not None)
            else None
        )
        live_p50 = round(float(stat["p50"]) * live_scale, 3)
        live_p95 = round(float(stat["p95"]) * live_scale, 3)
        live_max = round(float(stat["max"]) * live_scale, 3)
        live_latest = round(float(stat["latest"]) * live_scale, 3)
        ratio = round(live_p50 / lab_val, 3) if (lab_val is not None and lab_val > 0.0) else None
        rows.append(
            {
                "dimension": dim,
                "label": label,
                "unit": unit,
                "lab_metric_key": lab_key,
                "lab_value": lab_val,
                "live_sample_kind": live_kind,
                "live_metric_name": live_metric,
                "live_count": int(stat["count"]),
                "live_p50": live_p50,
                "live_p95": live_p95,
                "live_max": live_max,
                "live_latest": live_latest,
                "live_p50_vs_lab_ratio": ratio,
            }
        )

    return {
        "db_path": live_obs["db_path"],
        "read_only_uri": live_obs["read_only_uri"],
        "table_exists": live_obs["table_exists"],
        "db_sha256_untouched": live_obs["db_sha256_untouched"],
        "wal_sha256_untouched": live_obs["wal_sha256_untouched"],
        "total_samples": live_obs["total_samples"],
        "session_count": live_obs["session_count"],
        "time_range_utc": live_obs["time_range_utc"],
        "live_summary_by_category": by_cat,
        "comparison_rows": rows,
    }


def default_perf_artifact_dir(now: datetime | None = None) -> Path:
    ts = (now or datetime.now()).strftime("%Y%m%d-%H%M%S")
    return (REPO_ROOT / "artifacts" / f"{ts}-perf-bench").resolve()


def resolve_output_paths(
    output_arg: Path | None,
    markdown_arg: Path | None,
    *,
    offline_compare: bool = False,
    now: datetime | None = None,
) -> tuple[Path | None, Path | None]:
    if offline_compare:
        if output_arg is None and markdown_arg is None:
            base_dir = default_perf_artifact_dir(now)
            return base_dir / "comparison.json", base_dir / "comparison.md"
        return output_arg, markdown_arg
    base_dir = default_perf_artifact_dir(now) if (output_arg is None or markdown_arg is None) else None
    json_path = output_arg if output_arg is not None else (base_dir / "report.json" if base_dir is not None else None)
    md_path = markdown_arg if markdown_arg is not None else (base_dir / "report.md" if base_dir is not None else None)
    return json_path, md_path


def _fmt_val(val: float, unit: str) -> str:
    if unit in ("errs", "fails", "leaks", "hits", "count", "threads"):
        return f"{int(round(val))} {unit}"
    if abs(val) >= 1000:
        return f"{val:,.1f} {unit}"
    return f"{val:.2f} {unit}" if abs(val) >= 10 else f"{val:.3f} {unit}"


def render_markdown(
    report: dict[str, Any],
    comparison: list[dict[str, Any]] | None = None,
    *,
    regression_gate: dict[str, Any] | None = None,
    live_obs_comparison: dict[str, Any] | None = None,
) -> str:
    meta, cfg = report["metadata"], report["config"]
    dims = report["dimensions"]
    energy, disk, stab = dims["energy_thermal"], dims["disk_io_footprint"], dims["stability"]
    git_branch = meta.get("git_branch") or report.get("git_branch") or "unknown"
    git_commit = meta.get("git_commit") or report.get("git_commit") or meta.get("git_commit_short") or "unknown"
    git_commit_short = meta.get("git_commit_short") or (git_commit[:12] if git_commit != "unknown" else "unknown")
    git_dirty = meta.get("git_dirty") if "git_dirty" in meta else report.get("git_dirty", False)
    gate = (
        regression_gate
        if regression_gate is not None
        else (report.get("comparison_vs_baseline") or {}).get("regression_gate")
    )
    live_obs = live_obs_comparison if live_obs_comparison is not None else report.get("live_observability_comparison")

    lines: list[str] = [
        f"# IELTS Workbench 7-Dimension Performance Benchmark ({meta.get('label') or git_commit_short})",
        "",
        f"- **Timestamp (UTC)**: `{meta['timestamp_utc']}`",
        f"- **Git Commit**: `{git_commit}` (`{git_commit_short}`)",
        f"- **Git Branch**: `{git_branch}`",
        f"- **Git Dirty**: `{git_dirty}`",
        f"- **Host**: `{meta['cpu_brand']}` ({meta['cpu_cores']} cores, {meta['memory_gb']} GB RAM), macOS `{meta['macos_version']}` (`{meta['machine']}`)",
        f"- **Build Config**: `{meta['build_config']}` (`app={meta['app_kind']}`, `cli={meta['cli_kind']}`)",
        f"- **Mode / Scale**: `mode={cfg['mode']}`, `scale={cfg['scale']}x`, `iterations={cfg['iterations']}`",
        f"- **Thermal State**: `{meta['thermal_state']}`",
        f"- **Production DB Untouched**: `{stab['prod_db_sha256_untouched']}`",
        "",
    ]
    if comparison:
        lines += ["## Comparison vs Baseline", ""]
        if gate is not None:
            gate_status = "PASS" if gate["passed"] else "FAIL"
            lines.append(
                f"- **Regression Gate**: `{gate_status}` (enabled=`{gate['enabled']}`, "
                f"total_regressed=`{gate['total_regressed']}`, blocking=`{gate['blocking_regressed_count']}`, "
                f"ignored=`{gate['ignored_regressed_count']}`)"
            )
            if gate.get("blocking_regressions"):
                lines.append(f"- **Blocking Regressions**: {', '.join(f'`{k}`' for k in gate['blocking_regressions'])}")
            if gate.get("ignored_regressions"):
                lines.append(f"- **Ignored Regressions**: {', '.join(f'`{k}`' for k in gate['ignored_regressions'])}")
            lines.append("")
        lines += [
            "| Dimension | Metric | Baseline | Current | Delta % | Speedup | Status |",
            "| --- | --- | ---: | ---: | ---: | ---: | --- |",
        ]
        for r in comparison:
            delta_s = f"{r['delta_pct']:+.1f}%" if r["delta_pct"] is not None else "—"
            lines.append(
                f"| {r['dimension']} | {r['label']} | {_fmt_val(r['baseline'], r['unit'])} "
                f"| {_fmt_val(r['current'], r['unit'])} | {delta_s} | **{r['speedup_display']}** | {r['status']} |"
            )
    else:
        lines += [
            "## 7-Dimension Quantitative Summary",
            "",
            "| Dimension | Metric | Measured Value |",
            "| --- | --- | ---: |",
        ]
        for m in report["metrics"].values():
            lines.append(f"| {m['dimension']} | {m['label']} | **{_fmt_val(m['value'], m['unit'])}** |")

    if live_obs is not None:
        tr = live_obs.get("time_range_utc") or {}
        lines += [
            "",
            "## 实验室基准 vs 真实运行态 (Lab Benchmark vs Live Observability)",
            "",
            f"- **Live DB (Read-Only URI)**: `{live_obs['db_path']}` (`db_sha256_untouched={live_obs['db_sha256_untouched']}`, `wal_sha256_untouched={live_obs['wal_sha256_untouched']}`)",
            f"- **Observed Samples**: `{live_obs['total_samples']}` samples across `{live_obs['session_count']}` sessions (`{tr.get('first_ts') or '—'}` .. `{tr.get('last_ts') or '—'}`)",
            "",
        ]
        live_rows = live_obs.get("comparison_rows") or []
        if live_rows:
            lines += [
                "| Dimension | Metric | Lab Benchmark | Live p50 | Live p95 | Live Max | Live Samples | Live p50 / Lab |",
                "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |",
            ]
            for r in live_rows:
                lab_s = _fmt_val(r["lab_value"], r["unit"]) if r["lab_value"] is not None else "—"
                ratio_s = f"{r['live_p50_vs_lab_ratio']:.2f}x" if r["live_p50_vs_lab_ratio"] is not None else "—"
                lines.append(
                    f"| {r['dimension']} | {r['label']} | {lab_s} | {_fmt_val(r['live_p50'], r['unit'])} "
                    f"| {_fmt_val(r['live_p95'], r['unit'])} | {_fmt_val(r['live_max'], r['unit'])} "
                    f"| {r['live_count']} | {ratio_s} |"
                )
        else:
            note = (
                "Table `obs_perf_samples` does not exist in target DB."
                if not live_obs.get("table_exists")
                else "No `obs_perf_samples` rows found in target DB."
            )
            lines.append(f"_{note}_")

    lines += [
        "",
        "## Integrity & Audit Notes",
        "",
        f"- **SQLite Integrity / Foreign Keys**: integrity=`{stab['sqlite_integrity_ok']}`, fk=`{stab['sqlite_fk_ok']}`, external_cache_invalidation=`{stab['external_cache_invalidation_ok']}`",
        f"- **App Nap Ready**: `{energy['app_nap_ready']}` (blockers=`{energy['app_nap_blocker_count']}`, repeating_timers=`{energy['repeating_timer_count']}`, web_mutation_observers=`{energy['mutation_observer_count']}`)",
        f"- **Main-Thread Sync I/O Audit Hits**: `{disk['main_thread_sync_io_total_hits']}`",
        f"- **Font Resources Footprint**: `{disk['font_resources_size_kb']} KB`",
        "",
    ]
    top_syms = ((dims.get("ui_responsiveness", {}).get("active_view_sweep") or {}).get("sample_profile") or {}).get(
        "top_active_symbols"
    ) or []
    if top_syms:
        lines += [
            "### Top Active Main-Thread Symbols (`sample`)",
            "",
            *(f"- `{it['samples']}` samples — `{it['symbol']}`" for it in top_syms[:8]),
            "",
        ]
    return "\n".join(lines)


def print_terminal_summary(
    report: dict[str, Any],
    comparison: list[dict[str, Any]] | None = None,
    *,
    regression_gate: dict[str, Any] | None = None,
    live_obs_comparison: dict[str, Any] | None = None,
) -> None:
    meta = report["metadata"]
    git_short = meta.get("git_commit_short") or (meta.get("git_commit", "")[:12] or "unknown")
    print(
        f"\n=== IELTS Workbench 7-Dim Perf Benchmark [{meta['build_config']} | {meta.get('git_branch', 'unknown')}@{git_short} | dirty={meta.get('git_dirty', False)} | scale={report['config']['scale']}x] ==="
    )
    if comparison:
        print(f"{'Dimension':14s} {'Metric':34s} {'Baseline':>15s} {'Current':>15s} {'Speedup':>10s}  {'Status'}")
        print("-" * 102)
        for r in comparison:
            print(
                f"{r['dimension']:14s} {r['label']:34s} {_fmt_val(r['baseline'], r['unit']):>15s} {_fmt_val(r['current'], r['unit']):>15s} {r['speedup_display']:>10s}  {r['status']}"
            )
        if regression_gate is not None:
            gate_lbl = "PASS" if regression_gate["passed"] else "FAIL"
            print(
                f"\nRegression gate [{gate_lbl}]: enabled={regression_gate['enabled']}, "
                f"total_regressed={regression_gate['total_regressed']}, "
                f"blocking={regression_gate['blocking_regressed_count']}, "
                f"ignored={regression_gate['ignored_regressed_count']}"
            )
            if regression_gate["blocking_regressions"]:
                print(f"  Blocking regressions: {', '.join(regression_gate['blocking_regressions'])}")
    else:
        print(f"{'Dimension':14s} {'Metric':36s} {'Value':>18s}")
        print("-" * 72)
        for m in report["metrics"].values():
            print(f"{m['dimension']:14s} {m['label']:36s} {_fmt_val(m['value'], m['unit']):>18s}")

    live_obs = live_obs_comparison if live_obs_comparison is not None else report.get("live_observability_comparison")
    if live_obs is not None:
        print(
            f"\n--- Lab Benchmark vs Live Observability "
            f"(samples={live_obs['total_samples']}, sessions={live_obs['session_count']}, "
            f"db_untouched={live_obs['db_sha256_untouched']}) ---"
        )
        live_rows = live_obs.get("comparison_rows") or []
        if live_rows:
            print(f"{'Dimension':12s} {'Metric':42s} {'Lab':>13s} {'Live p50':>13s} {'Live p95':>13s} {'N':>6s}")
            print("-" * 105)
            for r in live_rows:
                lab_s = _fmt_val(r["lab_value"], r["unit"]) if r["lab_value"] is not None else "—"
                print(
                    f"{r['dimension']:12s} {r['label']:42s} {lab_s:>13s} "
                    f"{_fmt_val(r['live_p50'], r['unit']):>13s} {_fmt_val(r['live_p95'], r['unit']):>13s} {r['live_count']:>6d}"
                )
        else:
            print("  (no obs_perf_samples rows available)")


def run_benchmark(args: argparse.Namespace) -> dict[str, Any]:
    prod_sha_before = sha256_file(PROD_DB_PATH)
    build_info = build_products(args.config) if args.build else None
    bin_info = resolve_binaries(
        config=args.config,
        explicit_app=args.binary,
        explicit_cli=args.cli_binary,
        check_app_freshness=(args.mode != "cli-only" and not args.build),
        allow_stale=bool(args.allow_stale),
    )
    if bin_info["cli_binary"] is None:
        raise FileNotFoundError(
            "ielts-cli binary not found. Pass --build or run `swift build --package-path app` first."
        )
    if args.mode != "cli-only" and bin_info["app_binary"] is None:
        raise FileNotFoundError(
            "IELTSWorkbench app binary not found. Pass --build, --mode cli-only, or build app first."
        )

    temp_root = Path(tempfile.mkdtemp(prefix="ielts_perf_bench_"))
    telemetry = DarwinTelemetry()
    try:
        scaled_db = temp_root / "benchmark_scaled.db"
        fixture_counts = build_scaled_benchmark_db(scaled_db, scale=args.scale, seed_obs=bool(args.seed_obs))
        window_probe_bin = compile_native_window_probe(temp_root) if args.mode != "cli-only" else None
        premain_dylib = compile_premain_probe_dylib(temp_root)
        thermal = detect_thermal_state(window_probe_bin)
        meta = collect_host_metadata(bin_info, thermal)
        if args.label:
            meta["label"] = args.label
        if build_info:
            meta["build_info"] = build_info

        iterations = args.iterations if args.iterations is not None else (50 if args.mode == "full" else 25)
        cli_data = benchmark_cli_and_data(
            cli_bin=bin_info["cli_binary"],
            db_path=scaled_db,
            iterations=iterations,
            cli_launch_trials=5 if args.mode == "full" else 3,
            premain_dylib=premain_dylib,
            include_obs_workloads=bool(args.seed_obs),
            work_dir=temp_root,
        )
        sqlite_wal = benchmark_sqlite_disk_and_wal(temp_root, scaled_db)
        gui_data = (
            benchmark_gui_launch_idle_and_sweep(
                app_bin=bin_info["app_binary"],
                db_path=scaled_db,
                work_dir=temp_root,
                telemetry=telemetry,
                window_probe_bin=window_probe_bin,
                premain_dylib=premain_dylib,
                mode=args.mode,
                skip_practice=args.skip_practice,
                skip_leaks=args.skip_leaks,
            )
            if args.mode != "cli-only" and bin_info["app_binary"] is not None
            else None
        )
        stability_stress = benchmark_stability_stress(
            cli_bin=bin_info["cli_binary"], db_path=scaled_db, iterations=16 if args.mode == "full" else 8
        )
        static_audit = run_static_energy_and_io_audit(bin_info["app_bundle_dir"])

        app_bin, cli_bin, bundle_dir = bin_info["app_binary"], bin_info["cli_binary"], bin_info["app_bundle_dir"]
        app_bin_size = app_bin.stat().st_size if app_bin else 0
        cli_bin_size = cli_bin.stat().st_size if cli_bin else 0
        bundle_size = directory_size_bytes(bundle_dir) if bundle_dir else 0
        fonts_size = directory_size_bytes(APP_SOURCES / "Views" / "Resources" / "Fonts")
        scaled_db_size = scaled_db.stat().st_size if scaled_db.is_file() else 0

        bench_metrics = cli_data["bench"].get("benchmarks", {})
        rw_bench = bench_metrics.get("concurrent_rw_stress", {})
        gui_launch = (gui_data or {}).get("launch", {})
        gui_idle = (gui_data or {}).get("idle", {})
        gui_sweep = (gui_data or {}).get("sweep", {})

        def _sel(src: dict[str, Any], keys: tuple[str, ...]) -> dict[str, Any]:
            return {k: src.get(k) for k in keys}

        launch_gui_keys = (
            "cold_first_window_ms",
            "first_window_ms",
            "warm_restart_ms",
            "launch_cpu_ms",
            "dyld_pre_main",
            "dashboard_tti_gross_ms",
            "dashboard_tti_net_ms",
            "warm_resume_hide_unhide_ms",
            "warm_resume_cpu_burst_ms",
        )
        mem_idle_keys = (
            "dashboard_idle_main_phys_footprint_mb",
            "dashboard_idle_group_phys_footprint_mb",
            "dashboard_peak_phys_footprint_mb",
            "dashboard_webkit_helper_count",
        )
        cpu_idle_keys = (
            "dashboard_idle_main_cpu_pct",
            "dashboard_idle_group_cpu_pct",
            "dashboard_idle_main_threads",
            "dashboard_idle_group_threads",
        )
        energy_idle_keys = (
            "dashboard_idle_main_wakeups_per_s",
            "dashboard_idle_group_wakeups_per_s",
            "dashboard_idle_interrupt_wakeups_per_s",
            "dashboard_idle_main_power_mw",
            "dashboard_idle_group_power_mw",
        )
        energy_audit_keys = (
            "app_nap_ready",
            "app_nap_blocker_count",
            "app_nap_blocker_hits",
            "repeating_timer_count",
            "repeating_timer_sources",
            "mutation_observer_count",
            "mutation_observer_sources",
        )
        disk_idle_keys = (
            "dashboard_idle_logical_writes_kb",
            "dashboard_idle_physical_writes_kb",
            "projected_24h_idle_logical_writes_mb",
        )
        disk_audit_keys = (
            "main_thread_sync_io_total_hits",
            "sync_main_thread_db_mutations",
            "sync_main_thread_file_io_hits",
        )

        report: dict[str, Any] = {
            "git_commit": meta["git_commit"],
            "git_branch": meta["git_branch"],
            "git_dirty": meta["git_dirty"],
            "metadata": meta,
            "config": {
                "mode": args.mode,
                "scale": args.scale,
                "iterations": iterations,
                "gui_smoke_profile": args.mode == "quick",
                "seed_obs": bool(args.seed_obs),
                "fixture_counts": fixture_counts,
                "darwin_telemetry_available": telemetry.available,
            },
            "dimensions": {
                "launch": {
                    "cli_cold_invoke_ms": cli_data["cli_cold_invoke"],
                    "cli_dyld_stats": cli_data["cli_dyld_stats"],
                    **{f"app_{k}": gui_launch.get(k) for k in launch_gui_keys},
                },
                "ui_responsiveness": {
                    "cli_benchmarks": bench_metrics,
                    "feature_workloads_ms": cli_data["feature_workloads_ms"],
                    "active_view_sweep": gui_sweep if gui_data else None,
                },
                "memory": {
                    **_sel(gui_idle, mem_idle_keys),
                    "practice_process_group": (gui_data or {}).get("practice"),
                    "sweep_peak_phys_footprint_mb": gui_sweep.get("peak_phys_footprint_mb"),
                    "sweep_cycle_end_footprint_mb": gui_sweep.get("cycle_end_footprint_mb"),
                    "memory_growth_mb_per_cycle": gui_sweep.get("memory_growth_mb_per_cycle"),
                    "leaks": (gui_data or {}).get("leaks"),
                },
                "cpu_concurrency": {
                    **_sel(gui_idle, cpu_idle_keys),
                    "active_sweep_cpu_ms": gui_sweep.get("cpu_ms"),
                    "active_sweep_cpu_pct": gui_sweep.get("active_cpu_pct"),
                    "active_sweep_qos_breakdown": gui_sweep.get("qos_cpu_breakdown"),
                    "concurrent_rw_ops_per_sec": rw_bench.get("ops_per_sec"),
                    "concurrent_rw_busy_errors": rw_bench.get("busy_errors"),
                    "concurrent_rw_total_errors": rw_bench.get("errors"),
                },
                "energy_thermal": {
                    **_sel(gui_idle, energy_idle_keys),
                    "active_sweep_energy_mj": gui_sweep.get("energy_mj"),
                    "thermal": thermal,
                    **_sel(static_audit, energy_audit_keys),
                },
                "disk_io_footprint": {
                    **_sel(gui_idle, disk_idle_keys),
                    "active_sweep_logical_writes_kb": gui_sweep.get("logical_writes_kb"),
                    "active_sweep_physical_writes_kb": gui_sweep.get("physical_writes_kb"),
                    "sqlite_wal": sqlite_wal,
                    **_sel(static_audit, disk_audit_keys),
                    "app_bundle_size_mb": _mb(bundle_size, 3) if bundle_size > 0 else None,
                    "app_executable_size_mb": _mb(app_bin_size, 3) if app_bin_size > 0 else None,
                    "cli_executable_size_mb": _mb(cli_bin_size, 3) if cli_bin_size > 0 else None,
                    "app_macho_segments_bytes": parse_macho_segments(app_bin) if app_bin else {},
                    "font_resources_size_kb": _kb(fonts_size),
                    "scaled_db_size_mb": _mb(scaled_db_size, 3),
                },
                "stability": {
                    **{
                        f"stress_loop_{k}": stability_stress[k]
                        for k in ("iterations", "failures", "elapsed_ms", "crash_hang_free")
                    },
                    "sweep_exit_ok": gui_sweep.get("exit_ok") if gui_data else None,
                    "sqlite_integrity_ok": sqlite_wal["integrity_ok"],
                    "sqlite_fk_ok": sqlite_wal["foreign_key_ok"],
                    "external_cache_invalidation_ok": bool(
                        cli_data["bench"].get("external_cache_invalidation_verified")
                    ),
                    "prod_db_sha256_untouched": prod_sha_before == sha256_file(PROD_DB_PATH),
                },
            },
        }
        report["metrics"] = extract_flat_metrics(report)
        return report
    finally:
        if args.keep_temp:
            print(f"Kept temporary benchmark workspace: {temp_root}")
        else:
            shutil.rmtree(temp_root, ignore_errors=True)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Reproducible 7-dimension macOS performance benchmark harness for IELTS Workbench."
    )
    parser.add_argument(
        "--mode",
        choices=("full", "quick", "cli-only"),
        default="full",
        help="Benchmark depth: full, quick (GUI smoke profile), or cli-only.",
    )
    parser.add_argument(
        "--config",
        choices=("auto", "release", "debug"),
        default="auto",
        help="Binary configuration (default: auto, preferring Release).",
    )
    parser.add_argument(
        "--build", action="store_true", help="Build binaries cleanly for --config before running benchmarks."
    )
    parser.add_argument(
        "--scale", type=int, default=1, help="Synthetic DB scale factor (1 = 60 logs / 2k items / 500 clips)."
    )
    parser.add_argument(
        "--seed-obs",
        action="store_true",
        help="Seed realistic obs_* tables and benchmark obs-slo / obs-summary / obs-prune.",
    )
    parser.add_argument(
        "--allow-stale",
        action="store_true",
        help="Allow running GUI benchmarks against a dist .app bundle whose IELTSGitSHA differs from git HEAD.",
    )
    parser.add_argument(
        "--iterations",
        type=int,
        default=None,
        help="Inner iteration count passed to `ielts-cli bench` (default: 50 full, 25 quick).",
    )
    parser.add_argument("--label", default="", help="Optional label stored in report metadata.")
    parser.add_argument(
        "--binary", type=Path, default=None, help="Explicit path to IELTSWorkbench executable or .app bundle."
    )
    parser.add_argument("--cli-binary", type=Path, default=None, help="Explicit path to ielts-cli executable.")
    parser.add_argument(
        "--output",
        "--json-out",
        dest="output",
        type=Path,
        default=None,
        help="Write structured JSON benchmark report to this path (default: artifacts/<timestamp>-perf-bench/report.json).",
    )
    parser.add_argument(
        "--markdown",
        "--md-out",
        dest="markdown",
        type=Path,
        default=None,
        help="Write Markdown report (or comparison report) to this path (default: artifacts/<timestamp>-perf-bench/report.md).",
    )
    parser.add_argument("--compare", type=Path, default=None, help="Baseline JSON report to compare against.")
    parser.add_argument(
        "--against", type=Path, default=None, help="Candidate JSON report for offline comparison with --compare."
    )
    parser.add_argument(
        "--fail-on-regression",
        action="store_true",
        default=False,
        help="Exit with non-zero code 2 if any non-ignored metric in --compare has status REGRESSED.",
    )
    parser.add_argument(
        "--regression-ignore",
        action="append",
        default=[],
        metavar="METRIC",
        help="Metric key (or comma-separated keys / glob pattern) to ignore under --fail-on-regression (repeatable).",
    )
    parser.add_argument(
        "--compare-live-obs",
        type=Path,
        default=None,
        metavar="DB_PATH",
        help="SQLite DB path to compare lab benchmarks against live obs_perf_samples (opened strictly read-only via file:<path>?mode=ro).",
    )
    parser.add_argument(
        "--skip-practice", action="store_true", help="Skip live Practice WKWebView multi-process memory snapshot."
    )
    parser.add_argument(
        "--skip-leaks", action="store_true", help="Skip `/usr/bin/leaks` inspection on live app process."
    )
    parser.add_argument(
        "--keep-temp", action="store_true", help="Keep temporary benchmark directory on exit for debugging."
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.against is not None:
        if args.compare is None:
            parser.error("--against requires --compare <baseline.json>")
        base_report = json.loads(args.compare.expanduser().resolve().read_text(encoding="utf-8"))
        cand_report = json.loads(args.against.expanduser().resolve().read_text(encoding="utf-8"))
        comparison = compute_comparison(base_report, cand_report)
        gate = evaluate_regression_gate(
            comparison,
            enabled=args.fail_on_regression,
            ignore_patterns=args.regression_ignore,
        )
        live_obs_comp: dict[str, Any] | None = None
        if args.compare_live_obs is not None:
            live_obs = read_live_obs_perf_summary(args.compare_live_obs)
            live_obs_comp = build_live_obs_comparison(cand_report, live_obs)
            cand_report["live_observability_comparison"] = live_obs_comp

        print_terminal_summary(cand_report, comparison, regression_gate=gate, live_obs_comparison=live_obs_comp)
        json_out, md_out = resolve_output_paths(args.output, args.markdown, offline_compare=True)
        cand_meta = cand_report.get("metadata", {})
        git_meta = collect_git_metadata()
        if json_out is not None:
            payload: dict[str, Any] = {
                "git_commit": cand_meta.get("git_commit") or cand_report.get("git_commit") or git_meta["git_commit"],
                "git_branch": cand_meta.get("git_branch") or cand_report.get("git_branch") or git_meta["git_branch"],
                "git_dirty": bool(cand_meta.get("git_dirty", cand_report.get("git_dirty", git_meta["git_dirty"]))),
                "baseline": base_report.get("metadata", {}),
                "current": cand_meta,
                "regression_gate": gate,
                "comparison": comparison,
            }
            if live_obs_comp is not None:
                payload["live_observability_comparison"] = live_obs_comp
            print(
                f"\nJSON report written to: {_write_text(json_out, json.dumps(payload, ensure_ascii=False, indent=2))}"
            )
        if md_out is not None:
            print(
                f"Markdown report written to: "
                f"{_write_text(md_out, render_markdown(cand_report, comparison, regression_gate=gate, live_obs_comparison=live_obs_comp))}"
            )
        if live_obs_comp is not None and not (
            live_obs_comp["db_sha256_untouched"] and live_obs_comp["wal_sha256_untouched"]
        ):
            print("Error: Live observability DB checksum changed unexpectedly.", file=sys.stderr)
            return 1
        return 0 if gate["passed"] else REGRESSION_EXIT_CODE

    try:
        report = run_benchmark(args)
    except StaleBinaryError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    comparison: list[dict[str, Any]] | None = None
    gate: dict[str, Any] | None = None
    if args.compare is not None:
        baseline_path = args.compare.expanduser().resolve()
        baseline_report = json.loads(baseline_path.read_text(encoding="utf-8"))
        comparison = compute_comparison(baseline_report, report)
        gate = evaluate_regression_gate(
            comparison,
            enabled=args.fail_on_regression,
            ignore_patterns=args.regression_ignore,
        )
        report["comparison_vs_baseline"] = {
            "baseline_path": str(baseline_path),
            "baseline_commit": baseline_report.get("metadata", {}).get("git_commit_short"),
            "regression_gate": gate,
            "rows": comparison,
        }
    elif args.fail_on_regression:
        print("Note: --fail-on-regression requires --compare <baseline.json> to evaluate regressions.", file=sys.stderr)

    live_obs_comp = None
    if args.compare_live_obs is not None:
        live_obs = read_live_obs_perf_summary(args.compare_live_obs)
        live_obs_comp = build_live_obs_comparison(report, live_obs)
        report["live_observability_comparison"] = live_obs_comp

    print_terminal_summary(report, comparison, regression_gate=gate, live_obs_comparison=live_obs_comp)
    json_out, md_out = resolve_output_paths(args.output, args.markdown, offline_compare=False)
    if json_out is not None:
        print(f"\nJSON report written to: {_write_text(json_out, json.dumps(report, ensure_ascii=False, indent=2))}")
    if md_out is not None:
        print(
            f"Markdown report written to: "
            f"{_write_text(md_out, render_markdown(report, comparison, regression_gate=gate, live_obs_comparison=live_obs_comp))}"
        )

    stab = report["dimensions"]["stability"]
    live_obs_untouched = (
        True
        if live_obs_comp is None
        else bool(live_obs_comp["db_sha256_untouched"] and live_obs_comp["wal_sha256_untouched"])
    )
    ok = (
        stab["stress_loop_failures"] == 0
        and live_obs_untouched
        and all(
            stab[k]
            for k in (
                "sqlite_integrity_ok",
                "sqlite_fk_ok",
                "external_cache_invalidation_ok",
                "prod_db_sha256_untouched",
            )
        )
    )
    if not ok:
        return 1
    if gate is not None and not gate["passed"]:
        return REGRESSION_EXIT_CODE
    return 0


if __name__ == "__main__":
    sys.exit(main())
