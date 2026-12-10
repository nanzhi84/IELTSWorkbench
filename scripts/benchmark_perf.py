#!/usr/bin/env python3
"""Reproducible 7-dimension macOS performance benchmark & audit harness for IELTS Workbench.

Measures real, non-fabricated performance metrics across all 7 macOS app dimensions
using isolated temporary SQLite databases (NEVER mutating production `data/ielts.db`),
real `IELTSWorkbench` and `ielts-cli` binaries (Release & Debug aware), and native
Darwin kernel/profiling facilities (`proc_pid_rusage` v4, `proc_pidinfo`, `mach_timebase_info`,
`CGWindowListCopyWindowInfo`, `sample`, `leaks`, `size`, `pmset`, `DYLD_PRINT_STATISTICS`):

  1. Launch               : Cold/warm first-window launch, pre-main dyld, Dashboard TTI,
                            warm hide/unhide resume, `ielts-cli` cold invoke latency.
  2. UI Responsiveness    : `ielts-cli bench` cold/hot micro-benchmarks, post-98a164f CLI
                            feature workloads (priority clip list, writing review hierarchy,
                            local dictionary parse, capture parse & richness), live multi-view
                            render sweep, `sample` main-thread active % & micro-hang detection.
  3. Memory               : Real Darwin `phys_footprint` (steady-state & lifetime peak),
                            multi-process group aggregate (main app + WebKit helpers),
                            multi-cycle sweep growth slope, `leaks` check.
  4. CPU & Concurrency    : Idle CPU % (main & process group), thread count (`proc_taskinfo`),
                            active sweep CPU & QoS breakdown, 4-reader + 1-writer WAL throughput
                            & `SQLITE_BUSY` contention check.
  5. Energy & Thermal     : Idle package/interrupt wakeups/s, Apple Silicon hardware energy
                            (mW idle, mJ active sweep), thermal state, App Nap readiness &
                            timer/observer wakeup source audit.
  6. Disk I/O & Footprint : Logical & physical disk writes (idle + projected 24h idle writes +
                            active sweep), SQLite WAL write latency & page churn, main-thread
                            sync I/O static audit, `.app`/Mach-O/font/DB disk footprint.
  7. Stability            : Crash-free & hang-free rapid stress loop, SQLite `integrity_check`
                            & `foreign_key_check`, external `PRAGMA data_version` cache
                            invalidation check, production DB SHA-256 untouched verification.

Examples:
  # Run full Release benchmark and save JSON + Markdown reports
  python3 scripts/benchmark_perf.py --config release --output /tmp/base.json --markdown /tmp/base.md

  # Fast 7-dimension check on current build
  python3 scripts/benchmark_perf.py --mode quick --output /tmp/cand.json --compare /tmp/base.json

  # Offline comparison of two saved JSON reports
  python3 scripts/benchmark_perf.py --compare /tmp/base.json --against /tmp/cand.json --markdown /tmp/diff.md
"""

from __future__ import annotations

import argparse
import ctypes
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
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"
APP_SOURCES = APP_DIR / "Sources"
VIEWS_DIR = APP_SOURCES / "Views"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
BUILD_APP_SCRIPT = APP_DIR / "scripts" / "build_app.sh"
PROD_DB_PATH = REPO_ROOT / "data" / "ielts.db"
FIXTURES_DIR = REPO_ROOT / "tests" / "fixtures"

SCHEMA_VERSION = "1.0.0"

# Direction constants for speedup ratio calculation
LOWER_IS_BETTER = "lower_is_better"
HIGHER_IS_BETTER = "higher_is_better"
INFO_ONLY = "info"


# ---------------------------------------------------------------------------
# Darwin Kernel Telemetry via libSystem.B.dylib (`proc_pid_rusage`, `proc_pidinfo`)
# ---------------------------------------------------------------------------

RUSAGE_INFO_V4 = 4
PROC_PIDTASKINFO = 4


class MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


class RusageInfoV4(ctypes.Structure):
    """Exact 296-byte macOS `<sys/resource.h>` `struct rusage_info_v4` layout."""

    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
        ("ri_cpu_time_qos_default", ctypes.c_uint64),
        ("ri_cpu_time_qos_maintenance", ctypes.c_uint64),
        ("ri_cpu_time_qos_background", ctypes.c_uint64),
        ("ri_cpu_time_qos_utility", ctypes.c_uint64),
        ("ri_cpu_time_qos_legacy", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_initiated", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_interactive", ctypes.c_uint64),
        ("ri_billed_system_time", ctypes.c_uint64),
        ("ri_serviced_system_time", ctypes.c_uint64),
        ("ri_logical_writes", ctypes.c_uint64),
        ("ri_lifetime_max_phys_footprint", ctypes.c_uint64),
        ("ri_instructions", ctypes.c_uint64),
        ("ri_cycles", ctypes.c_uint64),
        ("ri_billed_energy", ctypes.c_uint64),
        ("ri_serviced_energy", ctypes.c_uint64),
        ("ri_interval_max_phys_footprint", ctypes.c_uint64),
        ("ri_runnable_time", ctypes.c_uint64),
    ]


class ProcTaskInfo(ctypes.Structure):
    """Exact macOS `<sys/proc_info.h>` `struct proc_taskinfo` layout."""

    _fields_ = [
        ("pti_virtual_size", ctypes.c_uint64),
        ("pti_resident_size", ctypes.c_uint64),
        ("pti_total_user", ctypes.c_uint64),
        ("pti_total_system", ctypes.c_uint64),
        ("pti_threads_user", ctypes.c_uint64),
        ("pti_threads_system", ctypes.c_uint64),
        ("pti_policy", ctypes.c_int32),
        ("pti_faults", ctypes.c_int32),
        ("pti_pageins", ctypes.c_int32),
        ("pti_cow_faults", ctypes.c_int32),
        ("pti_messages_sent", ctypes.c_int32),
        ("pti_messages_received", ctypes.c_int32),
        ("pti_syscalls_mach", ctypes.c_int32),
        ("pti_syscalls_unix", ctypes.c_int32),
        ("pti_csw", ctypes.c_int32),
        ("pti_threadnum", ctypes.c_int32),
        ("pti_numrunning", ctypes.c_int32),
        ("pti_priority", ctypes.c_int32),
    ]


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
    """Zero-dependency Darwin kernel telemetry reader using `libSystem.B.dylib`."""

    def __init__(self) -> None:
        self._available = sys.platform == "darwin"
        self._lib: ctypes.CDLL | None = None
        self._ns_per_tick: float = 1.0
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
        rc = self._lib.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(RUSAGE_INFO_V4), ctypes.byref(ri))
        if rc != 0:
            return None

        pti = ProcTaskInfo()
        task_rc = self._lib.proc_pidinfo(
            ctypes.c_int(pid),
            ctypes.c_int(PROC_PIDTASKINFO),
            ctypes.c_uint64(0),
            ctypes.byref(pti),
            ctypes.c_int(ctypes.sizeof(pti)),
        )
        thread_count = int(pti.pti_threadnum) if task_rc == ctypes.sizeof(pti) else 0
        csw = int(pti.pti_csw) if task_rc == ctypes.sizeof(pti) else 0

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
            thread_count=thread_count,
            context_switches=csw,
            pageins=int(ri.ri_pageins),
        )

    def discover_process_group(self, root_pid: int) -> list[tuple[int, str]]:
        """Discover `root_pid` plus all descendant processes (including WebKit helpers)."""
        res = subprocess.run(
            ["/bin/ps", "-axo", "pid=,ppid=,comm="],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode != 0:
            return [(root_pid, "IELTSWorkbench")]

        children_by_ppid: dict[int, list[tuple[int, str]]] = {}
        comm_by_pid: dict[int, str] = {}
        for line in res.stdout.splitlines():
            parts = line.strip().split(None, 2)
            if len(parts) < 3:
                continue
            try:
                pid = int(parts[0])
                ppid = int(parts[1])
            except ValueError:
                continue
            comm = parts[2].strip()
            comm_by_pid[pid] = comm
            children_by_ppid.setdefault(ppid, []).append((pid, comm))

        if root_pid not in comm_by_pid:
            return []

        visited: set[int] = {root_pid}
        queue: list[tuple[int, str]] = [(root_pid, comm_by_pid[root_pid])]
        ordered: list[tuple[int, str]] = []
        while queue:
            cur_pid, cur_comm = queue.pop(0)
            ordered.append((cur_pid, cur_comm))
            for child_pid, child_comm in children_by_ppid.get(cur_pid, []):
                if child_pid not in visited:
                    visited.add(child_pid)
                    queue.append((child_pid, child_comm))
        return ordered

    def discover_webkit_pids(self) -> dict[int, str]:
        """Return currently running `com.apple.WebKit.*` helper PIDs -> comm."""
        res = subprocess.run(
            ["/bin/ps", "-axo", "pid=,comm="],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode != 0:
            return {}
        out: dict[int, str] = {}
        for line in res.stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) < 2:
                continue
            try:
                pid = int(parts[0])
            except ValueError:
                continue
            comm = parts[1].strip()
            if "webkit" in comm.lower():
                out[pid] = comm
        return out

    def sample_process_group(
        self,
        root_pid: int,
        *,
        preexisting_webkit_pids: set[int] | None = None,
    ) -> dict[int, tuple[str, ProcessSample]]:
        members = self.discover_process_group(root_pid)
        seen: set[int] = {pid for pid, _ in members}
        if preexisting_webkit_pids is not None:
            for wk_pid, wk_comm in self.discover_webkit_pids().items():
                if wk_pid not in preexisting_webkit_pids and wk_pid not in seen:
                    members.append((wk_pid, wk_comm))
                    seen.add(wk_pid)
        out: dict[int, tuple[str, ProcessSample]] = {}
        for pid, comm in members:
            sample = self.sample_pid(pid)
            if sample is not None:
                out[pid] = (comm, sample)
        return out


# ---------------------------------------------------------------------------
# Compiled Native Swift Window Probe (10ms First-Window & Hide/Unhide Resume)
# ---------------------------------------------------------------------------

_NATIVE_WINDOW_PROBE_SWIFT = r"""
import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: window_probe <wait|hide|unhide|thermal> <pid_or_0> [timeout_ms]\n", stderr)
    exit(2)
}

let mode = args[1]

if mode == "thermal" {
    let label: String
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: label = "nominal"
    case .fair: label = "fair"
    case .serious: label = "serious"
    case .critical: label = "critical"
    @unknown default: label = "unknown"
    }
    print(label)
    exit(0)
}

guard let targetPID = Int32(args[2]) else {
    fputs("Invalid pid\n", stderr)
    exit(2)
}

func findMainWindow(pid: Int32) -> [String: Any]? {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    for info in rawList {
        guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid else { continue }
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
        guard alpha > 0.01 else { continue }
        guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let w = bounds["Width"] as? Double,
              let h = bounds["Height"] as? Double,
              w >= 600, h >= 400
        else { continue }
        return [
            "wid": info[kCGWindowNumber as String] as? Int ?? 0,
            "w": Int(w.rounded()),
            "h": Int(h.rounded()),
        ]
    }
    return nil
}

if mode == "wait" {
    let timeoutMs = args.count >= 4 ? (Int(args[3]) ?? 15000) : 15000
    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(100, timeoutMs)) * 1_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if kill(targetPID, 0) != 0 {
            print("{\"found\":false,\"exited\":true}")
            exit(1)
        }
        if let win = findMainWindow(pid: targetPID) {
            let nowMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
            let payload: [String: Any] = ["found": true, "uptime_ms": nowMs, "window": win]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let s = String(data: data, encoding: .utf8) {
                print(s)
            }
            exit(0)
        }
        usleep(10_000) // 10ms polling granularity
    }
    print("{\"found\":false,\"timeout\":true}")
    exit(1)
}

if mode == "hide" || mode == "unhide" {
    guard let app = NSRunningApplication(processIdentifier: targetPID) else {
        print("{\"ok\":false,\"error\":\"no_running_app\"}")
        exit(1)
    }
    let startNs = DispatchTime.now().uptimeNanoseconds
    let ok: Bool
    if mode == "hide" {
        ok = app.hide()
    } else {
        let unhid = app.unhide()
        let activated = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        ok = unhid || activated
    }
    let deadline = startNs + 5_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        let visible = findMainWindow(pid: targetPID) != nil
        if (mode == "hide" && !visible) || (mode == "unhide" && visible) {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            print(String(format: "{\"ok\":%@,\"elapsed_ms\":%.3f}", ok ? "true" : "false", elapsedMs))
            exit(0)
        }
        usleep(5_000)
    }
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
    print(String(format: "{\"ok\":false,\"elapsed_ms\":%.3f,\"timeout\":true}", elapsedMs))
    exit(1)
}
"""


_PREMAIN_PROBE_C = r"""
#include <stdio.h>
#include <unistd.h>
#include <libproc.h>
#include <mach/mach_time.h>

__attribute__((constructor))
static void ielts_bench_premain_probe(void) {
    uint64_t now = mach_absolute_time();
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) == 0
        && now >= ri.ri_proc_start_abstime) {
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


def compile_premain_probe_dylib(work_dir: Path) -> Path | None:
    """Compile a tiny C constructor dylib measuring exact kernel `mach_absolute_time - ri_proc_start_abstime`."""
    if sys.platform != "darwin" or not Path("/usr/bin/clang").is_file():
        return None
    src = work_dir / "premain_probe.c"
    out = work_dir / "premain_probe.dylib"
    src.write_text(_PREMAIN_PROBE_C, encoding="utf-8")
    res = subprocess.run(
        ["/usr/bin/clang", "-shared", "-fPIC", "-O2", str(src), "-o", str(out)],
        capture_output=True,
        text=True,
        timeout=20,
    )
    return out if (res.returncode == 0 and out.is_file()) else None


def compile_native_window_probe(work_dir: Path) -> Path | None:
    """Compile the Swift window probe helper once into a native Mach-O binary."""
    src = work_dir / "window_probe.swift"
    out = work_dir / "window_probe"
    src.write_text(_NATIVE_WINDOW_PROBE_SWIFT, encoding="utf-8")
    res = subprocess.run(
        ["/usr/bin/swiftc", "-O", str(src), "-o", str(out)],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode == 0 and out.is_file():
        return out
    return None


# ---------------------------------------------------------------------------
# Realistic Scaled Isolated SQLite Fixture Builder (Zero Production Writes)
# ---------------------------------------------------------------------------


def sha256_file(path: Path) -> str | None:
    if not path.is_file():
        return None
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def build_scaled_benchmark_db(db_path: Path, *, scale: int = 1) -> dict[str, int]:
    """Create an isolated, realistic scaled SQLite DB (NEVER touching production data/ielts.db).

    Scale 1 matches `tests/test_performance_stability.py` (60 logs, 2,000 items, 500 clips,
    10 writing submissions, 10 speaking sessions, 20 materials) enriched with realistic
    `study_clips.priority` (0..3) and mixed Cambridge/legacy `source_test` formats.
    """
    scale = max(1, int(scale))
    if db_path.exists():
        db_path.unlink()
    for suffix in ("-wal", "-shm"):
        p = Path(f"{db_path}{suffix}")
        if p.exists():
            p.unlink()

    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode != 0:
        raise RuntimeError(f"init_db.py failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")

    conn = sqlite3.connect(str(db_path), timeout=10.0)
    try:
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 5000;")
        conn.execute("PRAGMA synchronous = OFF;")
        conn.execute("PRAGMA journal_mode = WAL;")

        error_types = (
            "lost_track",
            "distractor",
            "spelling_form",
            "single_miss",
            "locator_miss",
            "paraphrase_miss",
        )
        writing_essay = (
            "The charts compare household appliance ownership and weekly housework hours from 1920 to 2019. "
            "Overall, adoption of refrigerators and vacuum cleaners rose rapidly while domestic chores declined sharply. "
            "In 1920, washing machines stood at 40 percent before climbing steadily to 75 percent by 2019."
        )
        writing_review_json = json.dumps(
            {
                "overall_comment": "Clear overview with accurate trend comparisons.",
                "sentences": [
                    {
                        "index": i,
                        "original": f"The percentage of households with appliance {i} is growing so fast.",
                        "revised": f"The percentage of households owning appliance {i} rose rapidly.",
                        "upgraded": f"The two line graphs illustrate the proportion of households owning appliance {i}.",
                        "rationale": "Replace informal phrasing with precise academic collocations.",
                    }
                    for i in range(1, 7)
                ],
                "model_paragraphs": [
                    "The two line graphs compare the proportion of households owning three electrical appliances."
                ],
                "criteria": {
                    "ta": "Covers main trends accurately.",
                    "cc": "Logical paragraph progression.",
                    "lr": "Good range of trend verbs.",
                    "gra": "Mostly accurate complex sentences.",
                },
                "next_steps": ["Check subject-verb agreement in complex clauses."],
            },
            ensure_ascii=False,
        )

        # 1. Writing submissions + linked practice_logs
        writing_count = 10 * scale
        for idx in range(1, writing_count + 1):
            month = ((idx - 1) // 28) % 12 + 1
            day = (idx - 1) % 28 + 1
            practiced_date = f"2026-{month:02d}-{day:02d}"
            book = 15 + (idx % 5)
            test_no = ((idx - 1) % 4) + 1
            task_num = 1 if idx % 2 == 1 else 2
            task_type = f"task{task_num}"
            # Mix canonical and compact legacy Cambridge codes to exercise ReviewRecordHierarchy
            test_name = (
                f"剑{book} Test {test_no} Task {task_num}"
                if idx % 3 != 0
                else f"剑{book} C{book}-T{test_no}-T{task_num}"
            )
            band = 6.0 + (idx % 3) * 0.5
            sub_id = int(
                conn.execute(
                    """
                    INSERT INTO writing_submissions (
                        task_type, test_name, prompt_text, essay_text, word_count, duration_sec,
                        status, band_overall, tr_score, cc_score, lr_score, gra_score,
                        feedback_md, review_json, capture_fingerprint
                    )
                    VALUES (?, ?, ?, ?, ?, ?, 'graded', ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        task_type,
                        test_name,
                        "Summarize the information by selecting and reporting the main features.",
                        writing_essay,
                        186 + (idx % 60),
                        1200,
                        band,
                        6.0,
                        6.5,
                        6.0,
                        6.0,
                        "Structured response.",
                        writing_review_json,
                        f"bench-writing-{idx}",
                    ),
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    band_score, criteria_json, writing_submission_id, capture_fingerprint
                )
                VALUES (?, 'writing', 'koolearn', ?, 25, ?, ?, ?, ?);
                """,
                (
                    practiced_date,
                    f"剑{book} Test {test_no} Task {task_num}",
                    band,
                    json.dumps({"tr": 6.0, "cc": 6.5, "lr": 6.0, "gra": 6.0}),
                    sub_id,
                    f"bench-writing-{idx}",
                ),
            )

        # 2. Speaking sessions + 3 turns each + linked logs
        speaking_count = 10 * scale
        for idx in range(1, speaking_count + 1):
            month = ((idx - 1) // 28) % 12 + 1
            day = (idx - 1) % 28 + 1
            practiced_date = f"2026-{month:02d}-{day:02d}"
            band = 6.0 + (idx % 3) * 0.5
            sess_id = int(
                conn.execute(
                    """
                    INSERT INTO speaking_sessions (
                        practiced_date, topic_title, duration_min, band_overall,
                        fc_score, lr_score, gra_score, p_score, summary_md
                    )
                    VALUES (?, ?, 14, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        practiced_date,
                        f"话题演练 #{idx} / Technology & Work",
                        band,
                        band,
                        band,
                        6.0,
                        6.5,
                        "Fluent delivery with minor tense slips in Part 3.",
                    ),
                ).lastrowid
            )
            for part in (1, 2, 3):
                conn.execute(
                    """
                    INSERT INTO speaking_turns (
                        session_id, part, turn_order, examiner_question, user_transcript, turn_feedback
                    )
                    VALUES (?, ?, 1, ?, ?, ?);
                    """,
                    (
                        sess_id,
                        part,
                        f"Part {part} prompt for session {idx}",
                        f"I rely on structured study notes to review academic passages efficiently in session {idx}.",
                        "自然流畅；可将 study notes 升档为 consolidated revision notes。",
                    ),
                )
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    band_score, criteria_json, speaking_session_id
                )
                VALUES (?, 'speaking', 'agy_voice', ?, 14, ?, ?, ?);
                """,
                (
                    practiced_date,
                    f"话题演练 #{idx} / Technology & Work",
                    band,
                    json.dumps({"fc": band, "lr": band, "gra": 6.0, "p": 6.5}),
                    sess_id,
                ),
            )

        # 3. Objective logs (Listening + Reading) x 50 questions each + materials
        objective_count = 40 * scale
        question_rows: list[tuple[Any, ...]] = []
        material_rows: list[tuple[Any, ...]] = []
        sample_blocks = json.dumps(
            [
                {
                    "id": f"p{b}",
                    "label": chr(64 + b),
                    "text": (
                        f"Paragraph {chr(64 + b)} examines sustainable urban transit networks, "
                        "commuter habits, and municipal energy conservation across metropolitan regions."
                    ),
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

        for idx in range(1, objective_count + 1):
            skill = "listening" if idx <= (objective_count // 2) else "reading"
            skill_idx = idx if skill == "listening" else idx - (objective_count // 2)
            book = 15 + (skill_idx % 5)
            test_no = (skill_idx % 4) + 1
            part_no = (skill_idx % 4) + 1 if skill == "listening" else (skill_idx % 3) + 1
            month = ((idx - 1) // 28) % 12 + 1
            day = (idx - 1) % 28 + 1
            practiced_date = f"2026-{month:02d}-{day:02d}"
            raw_score = 26 + (idx % 12)
            band = 6.0 + (idx % 4) * 0.5
            unit_label = f"Part {part_no}" if skill == "listening" else f"Passage {part_no}"
            test_name = f"剑{book} Test {test_no} {unit_label}"

            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, duration_min,
                        raw_score, band_score, total_questions, capture_fingerprint
                    )
                    VALUES (?, ?, 'koolearn', ?, 30, ?, ?, 50, ?);
                    """,
                    (
                        practiced_date,
                        skill,
                        test_name,
                        raw_score,
                        band,
                        f"bench-{skill}-{idx}",
                    ),
                ).lastrowid
            )

            if skill_idx <= 20 * scale and (idx % 2 == 1):
                material_rows.append(
                    (
                        log_id,
                        part_no,
                        f"Material Title for {test_name}",
                        sample_blocks,
                        sample_groups,
                    )
                )

            for q_num in range(1, 51):
                is_correct = 1 if (q_num % 4 != 0) else 0
                is_guessed = 1 if (is_correct == 1 and q_num % 11 == 0) else 0
                err_code = "" if is_correct else error_types[(idx + q_num) % len(error_types)]
                q_part = ((q_num - 1) % 4) + 1 if skill == "listening" else ((q_num - 1) % 3) + 1
                question_rows.append(
                    (
                        log_id,
                        q_num,
                        q_part,
                        "gap_fill" if q_num % 2 == 0 else "mcq",
                        f"Question {q_num} stem regarding sustainable urban transit policy.",
                        f"ans{q_num}" if is_correct else f"wrong{q_num}",
                        f"ans{q_num}",
                        is_correct,
                        is_guessed,
                        err_code,
                        err_code,
                        "" if is_correct else f"Missed key paraphrase near item {q_num}.",
                        0,
                        '{"block_id":"p1","quote":"sustainable urban transit networks"}',
                    )
                )

        conn.executemany(
            """
            INSERT INTO question_items (
                log_id, q_num, part, question_type, question_text, user_answer,
                correct_answer, is_correct, is_guessed, auto_error_type, agy_error_type,
                agy_diagnosis, group_index, evidence_anchor_json
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            question_rows,
        )
        conn.executemany(
            """
            INSERT INTO practice_materials (
                log_id, part, title, content_blocks_json, question_groups_json
            )
            VALUES (?, ?, ?, ?, ?);
            """,
            material_rows,
        )

        # 4. Study clips (500 * scale) with priority tiers 0..3 & mixed writing source_test formats
        clip_count = 500 * scale
        skills = ("listening", "reading", "writing", "speaking")
        clip_rows: list[tuple[Any, ...]] = []
        for idx in range(1, clip_count + 1):
            skill = skills[idx % 4]
            book = 15 + (idx % 5)
            test_no = (idx % 4) + 1
            term = f"collocation_{idx:04d}"
            sentence = (
                f"Researchers emphasize that {term} significantly improves empirical accuracy in study {idx}."
            )
            h_start = sentence.index(term)
            h_end = h_start + len(term)
            if skill == "writing":
                task_no = 1 if idx % 2 == 1 else 2
                source_test = (
                    f"剑{book} Test {test_no} Task {task_no}"
                    if idx % 3 != 0
                    else f"剑{book} C{book}-T{test_no}-T{task_no}"
                )
            elif skill == "listening":
                source_test = f"剑{book} Test {test_no} Part {(idx % 4) + 1}"
            elif skill == "reading":
                source_test = f"剑{book} Test {test_no} Passage {(idx % 3) + 1}"
            else:
                source_test = f"话题演练 #{(idx % 10) + 1} / Technology & Work"
            priority = idx % 4  # 0=unrated, 1=low, 2=medium, 3=high
            clip_rows.append(
                (
                    term,
                    sentence,
                    h_start,
                    h_end,
                    f"Usage note for {term}" if idx % 3 == 0 else "",
                    f"学术搭配 #{idx}（用于高频替换与精准表达）",
                    skill,
                    source_test,
                    f"https://ielts.koolearn.com/practice/{idx}",
                    1 if idx % 5 == 0 else 0,
                    idx % 3,
                    priority,
                )
            )
        conn.executemany(
            """
            INSERT INTO study_clips (
                selected_text, context_sentence, highlight_start, highlight_end,
                note, meaning, skill, source_test, source_url, is_mastered, recall_streak, priority
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            clip_rows,
        )

        # 5. Active study plan + 8 tasks
        plan_id = int(
            conn.execute(
                """
                INSERT INTO plans (is_active, speaking_focus_json)
                VALUES (1, '{"part":3}');
                """
            ).lastrowid
        )
        plan_tasks = [
            (plan_id, 1, "reading", "限时 60m 刷 剑雅 16 Test 1 阅读", "practice:reading?entry=cambridge&book=16&test=1", 1),
            (plan_id, 2, "writing", "限时 40m 写 剑雅 16 Test 1 Task 2", "practice:writing?entry=cambridge&book=16&test=1&task=2", 1),
            (plan_id, 3, "speaking", "语音完成 AGY 口语全真模考", "", 0),
            (plan_id, 4, "listening", "限时刷 剑雅 16 Test 2 听力", "practice:listening?entry=cambridge&book=16&test=2", 0),
            (plan_id, 5, "reading", "复盘 剑雅 16 Test 1 阅读", "review:reading?test=%E5%89%9116%20Test%201", 0),
            (plan_id, 6, "writing", "复盘 剑雅 16 Test 1 Task 1", "review:writing?submission_id=1", 0),
            (plan_id, 7, "speaking", "复盘 近期口语模考", "review:speaking?session_id=1", 0),
            (plan_id, 8, "listening", "精听复盘 剑雅 16 Test 1 听力", "review:listening?test=%E5%89%9116%20Test%201", 0),
        ]
        conn.executemany(
            """
            INSERT INTO plan_tasks (plan_id, sort_order, skill, title, target_path, is_done)
            VALUES (?, ?, ?, ?, ?, ?);
            """,
            plan_tasks,
        )

        conn.commit()
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        conn.execute("PRAGMA synchronous = NORMAL;")

        counts = {
            table: int(conn.execute(f"SELECT COUNT(*) FROM {table};").fetchone()[0])
            for table in (
                "practice_logs",
                "question_items",
                "practice_materials",
                "writing_submissions",
                "speaking_sessions",
                "speaking_turns",
                "study_clips",
                "plans",
                "plan_tasks",
            )
        }
        return counts
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Binary Resolution & Optional Build
# ---------------------------------------------------------------------------


def resolve_binaries(
    *,
    config: str = "auto",
    explicit_app: Path | None = None,
    explicit_cli: Path | None = None,
) -> dict[str, Any]:
    """Locate `IELTSWorkbench` and `ielts-cli` binaries and infer build configuration."""

    def _check_exec(p: Path) -> Path | None:
        if p.suffix == ".app":
            p = p / "Contents" / "MacOS" / "IELTSWorkbench"
        if p.is_file() and os.access(p, os.X_OK):
            return p.resolve()
        return None

    app_candidates: list[tuple[str, Path]] = []
    cli_candidates: list[tuple[str, Path]] = []

    if explicit_app is not None:
        resolved = _check_exec(explicit_app.expanduser())
        if resolved is None:
            raise FileNotFoundError(f"App binary not found or not executable: {explicit_app}")
        app_candidates.append(("explicit", resolved))
    else:
        if config in ("auto", "release"):
            app_candidates.extend(
                [
                    ("release_bundle", REPO_ROOT / "dist" / "IELTSWorkbench.app" / "Contents" / "MacOS" / "IELTSWorkbench"),
                    ("release", APP_DIR / ".build" / "release" / "IELTSWorkbench"),
                ]
            )
        if config in ("auto", "debug"):
            app_candidates.append(("debug", APP_DIR / ".build" / "debug" / "IELTSWorkbench"))

    if explicit_cli is not None:
        resolved = _check_exec(explicit_cli.expanduser())
        if resolved is None:
            raise FileNotFoundError(f"CLI binary not found or not executable: {explicit_cli}")
        cli_candidates.append(("explicit", resolved))
    else:
        if config in ("auto", "release"):
            cli_candidates.append(("release", APP_DIR / ".build" / "release" / "ielts-cli"))
        if config in ("auto", "debug"):
            cli_candidates.append(("debug", APP_DIR / ".build" / "debug" / "ielts-cli"))

    app_bin: Path | None = None
    app_kind = "missing"
    for kind, cand in app_candidates:
        found = _check_exec(cand)
        if found is not None:
            app_bin = found
            app_kind = kind
            break

    cli_bin: Path | None = None
    cli_kind = "missing"
    for kind, cand in cli_candidates:
        found = _check_exec(cand)
        if found is not None:
            cli_bin = found
            cli_kind = kind
            break

    app_bundle_dir: Path | None = None
    if app_bin is not None and app_bin.parent.name == "MacOS" and app_bin.parent.parent.name == "Contents":
        cand_bundle = app_bin.parent.parent.parent
        if cand_bundle.suffix == ".app":
            app_bundle_dir = cand_bundle

    detected_config = "unknown"
    if "release" in cli_kind or "release" in app_kind:
        detected_config = "release"
    elif "debug" in cli_kind or "debug" in app_kind:
        detected_config = "debug"

    return {
        "requested_config": config,
        "detected_config": detected_config,
        "app_binary": app_bin,
        "app_kind": app_kind,
        "app_bundle_dir": app_bundle_dir,
        "cli_binary": cli_bin,
        "cli_kind": cli_kind,
    }


def build_products(config: str) -> dict[str, Any]:
    """Build `IELTSWorkbench` and `ielts-cli` cleanly for the requested configuration."""
    effective = "release" if config in ("auto", "release") else "debug"
    t0 = time.monotonic()
    if effective == "release":
        r_app = subprocess.run(
            ["/bin/bash", str(BUILD_APP_SCRIPT), "--release"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=300,
        )
        if r_app.returncode != 0:
            raise RuntimeError(f"Release app build failed:\n{r_app.stdout}\n{r_app.stderr}")
        r_cli = subprocess.run(
            ["swift", "build", "-c", "release", "--package-path", str(APP_DIR), "--product", "ielts-cli"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=300,
        )
        if r_cli.returncode != 0:
            raise RuntimeError(f"Release ielts-cli build failed:\n{r_cli.stdout}\n{r_cli.stderr}")
    else:
        r_dbg = subprocess.run(
            ["swift", "build", "--package-path", str(APP_DIR), "-Xswiftc", "-warnings-as-errors"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=300,
        )
        if r_dbg.returncode != 0:
            raise RuntimeError(f"Debug swift build failed:\n{r_dbg.stdout}\n{r_dbg.stderr}")
    return {"built_config": effective, "build_elapsed_s": round(time.monotonic() - t0, 2)}


# ---------------------------------------------------------------------------
# Parsing Helpers: `DYLD_PRINT_STATISTICS`, `sample`, `size -m`, `leaks`
# ---------------------------------------------------------------------------


def parse_dyld_statistics(stderr_text: str) -> dict[str, float] | None:
    """Parse pre-main dyld statistics from stderr (supports classic and dyld4 formats)."""
    if not stderr_text:
        return None
    out: dict[str, float] = {}
    unit_pat = r"(milliseconds?|ms|seconds?|s)"
    m_total = re.search(rf"Total pre-main time:\s*([0-9.]+)\s*{unit_pat}\b", stderr_text, re.IGNORECASE)
    if m_total:
        val = float(m_total.group(1))
        unit = m_total.group(2).lower()
        out["total_pre_main_ms"] = round(val * 1000.0 if unit in ("s", "second", "seconds") else val, 3)

    for key, label_pat in (
        ("dylib_loading_ms", r"dylib loading time:\s*([0-9.]+)\s*"),
        ("rebase_binding_ms", r"rebase/binding time:\s*([0-9.]+)\s*"),
        ("objc_setup_ms", r"ObjC setup time:\s*([0-9.]+)\s*"),
        ("initializer_ms", r"initializer time:\s*([0-9.]+)\s*"),
    ):
        m = re.search(rf"{label_pat}{unit_pat}\b", stderr_text, re.IGNORECASE)
        if m:
            val = float(m.group(1))
            unit = m.group(2).lower()
            out[key] = round(val * 1000.0 if unit in ("s", "second", "seconds") else val, 3)

    if "total_pre_main_ms" not in out:
        m_probe = re.search(r"IELTS_PREMAIN_MS=([0-9.]+)", stderr_text)
        if m_probe:
            out["total_pre_main_ms"] = round(float(m_probe.group(1)), 3)
            out["source_constructor_probe"] = 1.0

    return out if out else None


def parse_sample_output(sample_text: str) -> dict[str, Any]:
    """Extract main-thread active %, idle samples, and top non-idle frames from `/usr/bin/sample`."""
    lines = sample_text.splitlines()
    main_start = -1
    main_end = len(lines)
    total_main_samples = 0

    for idx, line in enumerate(lines):
        if main_start == -1 and re.search(
            r"Thread_\d+(?::\s*Main Thread\b|\s+DispatchQueue_1:\s*com\.apple\.main-thread\b)",
            line,
        ):
            main_start = idx
            m_hdr = re.match(r"^\s*(\d+)\s+Thread_\d+", line)
            if m_hdr:
                total_main_samples = int(m_hdr.group(1))
            continue
        if main_start != -1 and idx > main_start:
            if (
                re.match(r"^\s*(?:\d+\s+)?Thread_\d+", line)
                or line.startswith("Total number in stack")
                or line.startswith("Sort by top of stack")
                or line.startswith("Binary Images:")
            ):
                main_end = idx
                break

    if main_start == -1:
        return {
            "parsed": False,
            "total_main_samples": 0,
            "idle_samples": 0,
            "active_samples": 0,
            "main_thread_active_pct": None,
            "top_active_symbols": [],
        }

    main_lines = lines[main_start:main_end]
    if total_main_samples <= 0:
        for ln in main_lines[1:6]:
            m = re.match(r"^\s*[+|!: ]*\s*(\d+)\s+", ln)
            if m:
                total_main_samples = int(m.group(1))
                break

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

    for ln in main_lines[1:]:
        m = re.match(r"^\s*[+|!: ]*(\d+)\s+(.+)$", ln)
        if not m:
            continue
        cnt = int(m.group(1))
        sym = m.group(2).strip()
        if any(tok in sym for tok in ("mach_msg2_trap", "mach_msg_trap")):
            idle_samples = max(idle_samples, cnt)
        # Collect app-relevant or non-idle frames
        if any(marker in sym for marker in idle_markers):
            continue
        # Clean leading address/offset noise
        clean_sym = re.sub(r"\s+\(in [^)]+\)\s+.*$", "", sym).strip()
        if any(
            app_hint in sym
            for app_hint in ("IELTSWorkbench", "IELTSData", "IELTSViews", "IELTSWeb", "sqlite3_", "CoreText", "NSLayoutManager")
        ):
            leaf_counts[clean_sym] = max(leaf_counts.get(clean_sym, 0), cnt)

    if total_main_samples <= 0:
        return {
            "parsed": False,
            "total_main_samples": 0,
            "idle_samples": 0,
            "active_samples": 0,
            "main_thread_active_pct": None,
            "top_active_symbols": [],
        }

    active_samples = max(0, total_main_samples - idle_samples)
    active_pct = round(100.0 * active_samples / float(total_main_samples), 2)
    top_symbols = [
        {"symbol": sym, "samples": cnt}
        for sym, cnt in sorted(leaf_counts.items(), key=lambda kv: kv[1], reverse=True)[:10]
    ]
    return {
        "parsed": True,
        "total_main_samples": total_main_samples,
        "idle_samples": idle_samples,
        "active_samples": active_samples,
        "main_thread_active_pct": active_pct,
        "top_active_symbols": top_symbols,
    }


def parse_macho_segments(binary_path: Path) -> dict[str, int]:
    """Read Mach-O segment byte sizes (`__TEXT`, `__DATA`, `__DATA_CONST`, `__LINKEDIT`) via `size -m`."""
    res = subprocess.run(["/usr/bin/size", "-m", str(binary_path)], capture_output=True, text=True, timeout=10)
    if res.returncode != 0:
        return {}
    segments: dict[str, int] = {}
    for line in res.stdout.splitlines():
        m = re.match(r"^Segment\s+(__[A-Z0-9_]+):\s*(\d+)", line.strip())
        if m:
            segments[m.group(1)] = int(m.group(2))
    return segments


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
    if window_probe_bin is not None and window_probe_bin.is_file():
        r = subprocess.run([str(window_probe_bin), "thermal", "0"], capture_output=True, text=True, timeout=5)
        if r.returncode == 0 and r.stdout.strip():
            state = r.stdout.strip().lower()
    pm = subprocess.run(["/usr/bin/pmset", "-g", "therm"], capture_output=True, text=True, timeout=5)
    pm_text = (pm.stdout or "").strip()
    cpu_speed_limit = None
    m = re.search(r"CPU_Speed_Limit\s*=\s*(\d+)", pm_text)
    if m:
        cpu_speed_limit = int(m.group(1))
    return {
        "process_info_thermal_state": state,
        "cpu_speed_limit_pct": cpu_speed_limit if cpu_speed_limit is not None else 100,
        "pmset_raw": pm_text[:300],
    }


def collect_host_metadata(bin_info: dict[str, Any], thermal: dict[str, Any]) -> dict[str, Any]:
    def _cmd_out(cmd: list[str]) -> str:
        try:
            r = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=5)
            return r.stdout.strip() if r.returncode == 0 else ""
        except Exception:
            return ""

    mem_bytes = _cmd_out(["/usr/sbin/sysctl", "-n", "hw.memsize"])
    ncpu = _cmd_out(["/usr/sbin/sysctl", "-n", "hw.ncpu"])
    return {
        "schema_version": SCHEMA_VERSION,
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "git_branch": _cmd_out(["git", "rev-parse", "--abbrev-ref", "HEAD"]),
        "git_commit": _cmd_out(["git", "rev-parse", "HEAD"]),
        "git_commit_short": _cmd_out(["git", "rev-parse", "--short", "HEAD"]),
        "git_dirty": bool(_cmd_out(["git", "status", "--porcelain"])),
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
    if len(ordered) == 1:
        return ordered[0]
    k = (len(ordered) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return ordered[int(k)]
    return ordered[f] * (c - k) + ordered[c] * (k - f)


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


# ---------------------------------------------------------------------------
# Static Codebase Audits (App Nap / Timer Sources / Main-Thread Sync I/O)
# ---------------------------------------------------------------------------


def _load_perf_stability_helpers() -> tuple[Any, Any, Any]:
    """Reuse static analyzers from `tests/test_performance_stability.py` without duplicating logic."""
    tests_dir = str(REPO_ROOT / "tests")
    added = False
    if tests_dir not in sys.path:
        sys.path.insert(0, tests_dir)
        added = True
    try:
        from test_design_system_lint import strip_swift_comments_and_strings  # type: ignore
        from test_performance_stability import (  # type: ignore
            find_sync_main_thread_db_mutations,
            strip_js_comments_and_strings,
        )

        return find_sync_main_thread_db_mutations, strip_swift_comments_and_strings, strip_js_comments_and_strings
    except Exception:
        return None, None, None
    finally:
        if added and tests_dir in sys.path:
            sys.path.remove(tests_dir)


def run_static_energy_and_io_audit(app_bundle_dir: Path | None) -> dict[str, Any]:
    """Audit timer wakeup sources, App Nap readiness, and synchronous MainActor I/O."""
    find_sync_db, strip_swift, strip_js = _load_perf_stability_helpers()

    repeating_timer_hits: list[str] = []
    mutation_observer_hits: list[str] = []
    app_nap_blocker_hits: list[str] = []
    sync_db_mutation_hits: list[str] = []
    sync_file_io_hits: list[str] = []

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
        if src_path.suffix == ".swift":
            stripped = strip_swift(raw) if strip_swift else raw
        else:
            stripped = strip_js(raw) if strip_js else raw

        for idx, line in enumerate(stripped.splitlines(), start=1):
            if timer_re.search(line):
                repeating_timer_hits.append(f"{rel}:{idx}")
            if "new MutationObserver" in line:
                mutation_observer_hits.append(f"{rel}:{idx}")
            if app_nap_re.search(line):
                app_nap_blocker_hits.append(f"{rel}:{idx}")

        if src_path.suffix == ".swift" and src_path.is_relative_to(VIEWS_DIR):
            if find_sync_db is not None:
                sync_db_mutation_hits.extend(find_sync_db(raw, rel))
            # Check synchronous disk loads inside Views outside static/nonisolated/detached helpers
            for m in sync_file_io_re.finditer(stripped):
                line_no = stripped.count("\n", 0, m.start()) + 1
                # Allow documented ImageIO fallback in ReviewHelpers.decodeFallbackNSImageBitmap (runs off MainActor)
                # and GeistFonts static font data (lazy one-time cache).
                if rel.endswith("ReviewHelpers.swift") or rel.endswith("GeistFonts.swift"):
                    continue
                sync_file_io_hits.append(f"{rel}:{line_no}")

    # Check packaged Info.plist for NSAppSleepDisabled if bundle exists
    plist_disables_app_nap = False
    if app_bundle_dir is not None:
        plist_path = app_bundle_dir / "Contents" / "Info.plist"
        if plist_path.is_file():
            plist_text = plist_path.read_text(encoding="utf-8", errors="replace")
            if "NSAppSleepDisabled" in plist_text:
                plist_disables_app_nap = True
                app_nap_blocker_hits.append(f"{plist_path}:NSAppSleepDisabled")

    return {
        "repeating_timer_sources": repeating_timer_hits,
        "repeating_timer_count": len(repeating_timer_hits),
        "mutation_observer_sources": mutation_observer_hits,
        "mutation_observer_count": len(mutation_observer_hits),
        "app_nap_blocker_hits": app_nap_blocker_hits,
        "app_nap_blocker_count": len(app_nap_blocker_hits),
        "plist_disables_app_nap": plist_disables_app_nap,
        "app_nap_ready": len(app_nap_blocker_hits) == 0 and len(repeating_timer_hits) == 0,
        "sync_main_thread_db_mutations": sync_db_mutation_hits,
        "sync_main_thread_file_io_hits": sync_file_io_hits,
        "main_thread_sync_io_total_hits": len(sync_db_mutation_hits) + len(sync_file_io_hits),
    }


# ---------------------------------------------------------------------------
# Dimension Benchmarks
# ---------------------------------------------------------------------------


def _run_cli(
    cli_bin: Path,
    args: list[str],
    *,
    db_path: Path,
    stdin_text: str | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 90.0,
) -> tuple[subprocess.CompletedProcess[str], float]:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    if extra_env:
        env.update(extra_env)
    t0 = time.perf_counter()
    proc = subprocess.run(
        [str(cli_bin), *args],
        input=stdin_text,
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return proc, elapsed_ms


def benchmark_cli_and_data(
    *,
    cli_bin: Path,
    db_path: Path,
    iterations: int,
    cli_launch_trials: int,
    premain_dylib: Path | None = None,
) -> dict[str, Any]:
    """Run real `ielts-cli` cold launch, `bench`, feature workloads, and SQLite write/WAL checks."""
    # 1. Cold/warm invoke latency (uninstrumented) + dedicated pre-main probe
    cli_launch_times_ms: list[float] = []
    for _ in range(cli_launch_trials):
        proc, ms = _run_cli(cli_bin, ["db-stats", "--db", str(db_path)], db_path=db_path)
        if proc.returncode != 0:
            raise RuntimeError(f"ielts-cli db-stats failed: {proc.stderr}")
        cli_launch_times_ms.append(ms)

    cli_dyld_stats: dict[str, float] | None = None
    probe_env: dict[str, str] = {"DYLD_PRINT_STATISTICS": "1"}
    if premain_dylib is not None and premain_dylib.is_file():
        probe_env["DYLD_INSERT_LIBRARIES"] = str(premain_dylib)
        # Warm up newly compiled temp dylib once so one-time macOS AMFI scan doesn't skew pre-main time
        _run_cli(cli_bin, ["db-stats", "--db", str(db_path)], db_path=db_path, extra_env=probe_env)
    probe_proc, _ = _run_cli(cli_bin, ["db-stats", "--db", str(db_path)], db_path=db_path, extra_env=probe_env)
    if probe_proc.returncode == 0:
        cli_dyld_stats = parse_dyld_statistics(probe_proc.stderr)

    # 2. Core `ielts-cli bench` suite (cold/hot reads, inline diff, error classifier, 4R+1W concurrency)
    bench_proc, bench_wall_ms = _run_cli(
        cli_bin,
        ["bench", "--db", str(db_path), "--iterations", str(iterations)],
        db_path=db_path,
        timeout=120.0,
    )
    if bench_proc.returncode != 0:
        raise RuntimeError(f"ielts-cli bench failed (rc={bench_proc.returncode}):\n{bench_proc.stderr}")
    bench_payload = json.loads(bench_proc.stdout)

    # 3. Post-98a164f real feature CLI workloads (repeated to get stable medians)
    feature_trials = max(3, min(7, cli_launch_trials + 2))

    # 3a. Priority-filtered + priority-sorted clip list
    priority_clip_times_ms: list[float] = []
    for _ in range(feature_trials):
        proc, ms = _run_cli(
            cli_bin,
            ["clip-list", "--db", str(db_path), "--mastered", "unmastered", "--priority", "high", "--sort", "priority_first"],
            db_path=db_path,
        )
        if proc.returncode == 0:
            priority_clip_times_ms.append(ms)

    # 3b. Writing review switcher hierarchy + writing clipped texts scan
    writing_hierarchy_times_ms: list[float] = []
    for _ in range(feature_trials):
        proc, ms = _run_cli(
            cli_bin,
            ["review-switcher-inspect", "--db", str(db_path), "--segment", "writing"],
            db_path=db_path,
        )
        if proc.returncode == 0:
            writing_hierarchy_times_ms.append(ms)

    # 3c. Local dictionary parse on realistic multi-section Oxford Bilingual entry (long phrasal headword)
    synthetic_bilingual_def = (
        "give | BrE /ɡɪv/, AmE /ɡɪv/ | "
        "A. transitive verb ① 给；交给；赠送 ▸ to give sb sth 给某人某物 "
        "② 举办；举行 ▸ to give a lecture 发表演讲 "
        "B. intransitive verb ① 弯曲；坍塌 "
        + ("▸ sample usage sentence illustrating idiomatic context and nuances. " * 40)
        + "give away transitive verb ① 赠送；分发 ② 泄露秘密 "
        + "give in intransitive verb ① 屈服；让步 "
        + "give up | BrE /ɡɪv ʌp/, AmE /ɡɪv ʌp/ | "
        "A. transitive verb ① 放弃；戒除 ▸ She gave up smoking last year. "
        "B. intransitive verb ① 认输；投降 "
        + "give way intransitive verb ① 让路；倒塌"
    )
    dict_req = json.dumps(
        {
            "definition": synthetic_bilingual_def,
            "queried_term": "give up",
            "accent": "british",
        },
        ensure_ascii=False,
    )
    dict_parse_times_ms: list[float] = []
    for _ in range(feature_trials):
        proc, ms = _run_cli(cli_bin, ["dictionary-parse"], db_path=db_path, stdin_text=dict_req)
        if proc.returncode == 0:
            dict_parse_times_ms.append(ms)

    # 3d. Koolearn capture parser on real listening fixture
    capture_parse_times_ms: list[float] = []
    listening_fixture = FIXTURES_DIR / "koolearn_listening_capture.json"
    if listening_fixture.is_file():
        fixture_text = listening_fixture.read_text(encoding="utf-8")
        for _ in range(feature_trials):
            proc, ms = _run_cli(cli_bin, ["parse-capture"], db_path=db_path, stdin_text=fixture_text)
            if proc.returncode == 0:
                capture_parse_times_ms.append(ms)

    # 3e. Persisted capture richness check
    richness_times_ms: list[float] = []
    richness_req = json.dumps({"fingerprint": "bench-listening-1"})
    for _ in range(feature_trials):
        proc, ms = _run_cli(cli_bin, ["capture-richness"], db_path=db_path, stdin_text=richness_req)
        if proc.returncode == 0:
            richness_times_ms.append(ms)

    return {
        "cli_cold_invoke": summarize_samples(cli_launch_times_ms),
        "cli_dyld_stats": cli_dyld_stats,
        "bench_wall_ms": round(bench_wall_ms, 2),
        "bench": bench_payload,
        "feature_workloads_ms": {
            "clip_list_priority_filter": summarize_samples(priority_clip_times_ms),
            "review_switcher_writing": summarize_samples(writing_hierarchy_times_ms),
            "dictionary_parse_phrasal": summarize_samples(dict_parse_times_ms),
            "capture_parse_listening": summarize_samples(capture_parse_times_ms),
            "capture_richness_lookup": summarize_samples(richness_times_ms),
        },
    }


def benchmark_sqlite_disk_and_wal(work_dir: Path, source_scaled_db: Path) -> dict[str, Any]:
    """Measure SQLite warm write latency (single clip insert & 40-question batch tx) and WAL churn."""
    write_db = work_dir / "wal_write_bench.db"
    shutil.copy2(source_scaled_db, write_db)
    for suffix in ("-wal", "-shm"):
        side = Path(f"{source_scaled_db}{suffix}")
        if side.is_file():
            shutil.copy2(side, Path(f"{write_db}{suffix}"))

    conn = sqlite3.connect(str(write_db), timeout=10.0)
    try:
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA synchronous = NORMAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA temp_store = MEMORY;")
        conn.execute("PRAGMA cache_size = -4096;")
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")

        page_size = int(conn.execute("PRAGMA page_size;").fetchone()[0])
        wal_path = Path(f"{write_db}-wal")
        wal_before = wal_path.stat().st_size if wal_path.is_file() else 0

        # Warm-up 5 inserts
        for i in range(5):
            conn.execute(
                """
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end,
                    meaning, skill, source_test, priority
                ) VALUES (?, ?, 0, 10, 'warmup', 'reading', '剑16 Test 1 Passage 1', 2);
                """,
                (f"warmup_term_{i}", f"warmup_term_{i} in context."),
            )
            conn.commit()

        # 1. Measure 40 individual study_clip inserts (warm)
        clip_insert_us: list[float] = []
        for i in range(40):
            t0 = time.perf_counter_ns()
            conn.execute(
                """
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end,
                    meaning, skill, source_test, priority
                ) VALUES (?, ?, 0, 12, 'bench', 'listening', '剑16 Test 1 Part 1', 3);
                """,
                (f"wal_clip_{i:03d}", f"wal_clip_{i:03d} sentence for disk write latency."),
            )
            conn.commit()
            clip_insert_us.append((time.perf_counter_ns() - t0) / 1000.0)

        # 2. Measure 10 batch transactions of 1 practice_log + 40 question_items
        batch40_us: list[float] = []
        for b in range(10):
            t0 = time.perf_counter_ns()
            conn.execute("BEGIN IMMEDIATE;")
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, duration_min,
                        raw_score, band_score, total_questions, capture_fingerprint
                    ) VALUES ('2026-12-01', 'listening', 'koolearn', ?, 30, 32, 7.5, 40, ?);
                    """,
                    (f"剑19 Test {(b % 4) + 1}", f"wal-batch-{b}"),
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text, user_answer,
                    correct_answer, is_correct, is_guessed, auto_error_type
                ) VALUES (?, ?, ?, 'gap_fill', ?, 'ok', 'ok', 1, 0, '');
                """,
                [(log_id, q, ((q - 1) // 10) + 1, f"Q{q} stem") for q in range(1, 41)],
            )
            conn.commit()
            batch40_us.append((time.perf_counter_ns() - t0) / 1000.0)

        wal_after = wal_path.stat().st_size if wal_path.is_file() else 0
        wal_delta = max(0, wal_after - wal_before)

        integrity = conn.execute("PRAGMA integrity_check;").fetchone()[0]
        fk_rows = conn.execute("PRAGMA foreign_key_check;").fetchall()

        return {
            "page_size_bytes": page_size,
            "clip_insert_warm_us": summarize_samples(clip_insert_us),
            "batch_40q_tx_warm_us": summarize_samples(batch40_us),
            "wal_bytes_before": wal_before,
            "wal_bytes_after": wal_after,
            "wal_bytes_churn": wal_delta,
            "wal_pages_estimated": int(wal_delta // max(1, page_size)),
            "integrity_ok": str(integrity).lower() == "ok",
            "foreign_key_ok": len(fk_rows) == 0,
        }
    finally:
        conn.close()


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
    """Run real `IELTSWorkbench` GUI benchmarks across Launch, Idle, Sweep, Practice, Memory, Energy, Disk."""
    launch_trials = 3 if mode == "full" else 2
    idle_window_s = 5.0 if mode == "full" else 2.5
    sweep_scenes = (
        ["dashboard", "review-listening", "review-reading", "review-writing", "review-speaking", "clips", "clips-sprint"]
        if mode == "full"
        else ["dashboard", "review-listening", "review-writing", "clips"]
    )

    def _base_app_env(extra: dict[str, str] | None = None) -> dict[str, str]:
        env = os.environ.copy()
        for k in (
            "IELTS_CAPTURE_DIR",
            "IELTS_CAPTURE_SCENES",
            "IELTS_INITIAL_TAB",
            "IELTS_INITIAL_REVIEW",
            "IELTS_INITIAL_CLIPS_SPRINT",
            "IELTS_INITIAL_MENU_DEBUG",
            "IELTS_PREVIEW_CLIP_POPOVER",
            "IELTS_PREVIEW_CAPTURE_FIXTURE",
            "IELTS_MENU_DEBUG",
        ):
            env.pop(k, None)
        env["IELTS_DB_PATH"] = str(db_path)
        env["IELTS_APPEARANCE"] = "light"
        env["IELTS_CAPTURE_SIZE"] = "1280x820"
        if extra:
            env.update(extra)
        return env

    # --- 1. Cold & Warm First-Window Launch + Idle Observation + Warm Hide/Unhide + Leaks ---
    first_window_ms_list: list[float] = []
    launch_cpu_ms_list: list[float] = []
    dyld_stats: dict[str, float] | None = None
    warm_resume_ms_list: list[float] = []
    warm_resume_cpu_ms_list: list[float] = []

    idle_metrics: dict[str, Any] = {}
    leaks_info: dict[str, Any] = {"checked": False, "leaks_count": None}

    for trial in range(launch_trials):
        extra = {"IELTS_INITIAL_TAB": "dashboard"}
        env = _base_app_env(extra)
        pre_wk_dash = set(telemetry.discover_webkit_pids().keys())

        t_spawn = time.perf_counter()
        proc = subprocess.Popen(
            [str(app_bin)],
            env=env,
            cwd=str(REPO_ROOT),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        idle_sample_proc: subprocess.Popen[Any] | None = None
        try:
            win_appeared = False
            if window_probe_bin is not None:
                probe = subprocess.run(
                    [str(window_probe_bin), "wait", str(proc.pid), "15000"],
                    capture_output=True,
                    text=True,
                    timeout=18,
                )
                if probe.returncode == 0:
                    win_appeared = True
                    first_window_ms_list.append((time.perf_counter() - t_spawn) * 1000.0)
            else:
                time.sleep(0.8)
                win_appeared = proc.poll() is None

            # Allow initial async DB load + first frame paint to settle briefly
            time.sleep(0.5)
            post_launch = telemetry.sample_pid(proc.pid)
            if post_launch is not None:
                launch_cpu_ms_list.append(post_launch.total_cpu_ns / 1e6)

            # On final trial (warmest steady state), run full Idle observation + Warm Hide/Unhide + Leaks
            if trial == launch_trials - 1 and win_appeared and proc.poll() is None:
                # Let launch transient settle before idle window
                time.sleep(1.5)
                group_t0 = telemetry.sample_process_group(proc.pid, preexisting_webkit_pids=pre_wk_dash)
                main_t0 = telemetry.sample_pid(proc.pid)
                t_idle_start = time.monotonic()

                # Capture a short `sample` profile of Dashboard idle in background if full mode
                sample_out_path = work_dir / "dashboard_idle.sample.txt"
                if mode == "full" and Path("/usr/bin/sample").is_file():
                    idle_sample_proc = subprocess.Popen(
                        ["/usr/bin/sample", str(proc.pid), "1", "1", "-file", str(sample_out_path)],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )

                time.sleep(idle_window_s)
                if idle_sample_proc is not None:
                    try:
                        idle_sample_proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        idle_sample_proc.kill()
                        idle_sample_proc.wait(timeout=2)
                    idle_sample_proc = None

                t_idle_end = time.monotonic()
                dt_idle = max(0.01, t_idle_end - t_idle_start)
                group_t1 = telemetry.sample_process_group(proc.pid, preexisting_webkit_pids=pre_wk_dash)
                main_t1 = telemetry.sample_pid(proc.pid)

                if main_t0 is not None and main_t1 is not None:
                    main_cpu_delta_ns = max(0.0, main_t1.total_cpu_ns - main_t0.total_cpu_ns)
                    main_idle_cpu_pct = (main_cpu_delta_ns / 1e9) / dt_idle * 100.0
                    main_pkg_wkups = max(0, main_t1.pkg_idle_wakeups - main_t0.pkg_idle_wakeups)
                    main_int_wkups = max(0, main_t1.interrupt_wakeups - main_t0.interrupt_wakeups)
                    main_energy_nj = max(0, main_t1.total_energy_nj - main_t0.total_energy_nj)
                    main_log_writes = max(0, main_t1.logical_writes_bytes - main_t0.logical_writes_bytes)
                    main_phys_writes = max(0, main_t1.diskio_bytes_written - main_t0.diskio_bytes_written)

                    # Aggregate across full process group (main + any WebKit helpers)
                    agg_footprint = sum(s.phys_footprint_bytes for _, s in group_t1.values())
                    agg_peak = sum(s.peak_footprint_bytes for _, s in group_t1.values())
                    agg_threads = sum(s.thread_count for _, s in group_t1.values())
                    webkit_procs = [
                        {"pid": pid, "comm": comm, "phys_footprint_mb": round(s.phys_footprint_bytes / (1024**2), 2)}
                        for pid, (comm, s) in group_t1.items()
                        if pid != proc.pid and "webkit" in comm.lower()
                    ]
                    agg_cpu_delta_ns = 0.0
                    agg_wkups = 0
                    agg_energy_nj = 0
                    agg_log_writes = 0
                    agg_phys_writes = 0
                    for pid, (_, s1) in group_t1.items():
                        s0 = group_t0[pid][1] if pid in group_t0 else None
                        if s0 is not None:
                            agg_cpu_delta_ns += max(0.0, s1.total_cpu_ns - s0.total_cpu_ns)
                            agg_wkups += max(0, s1.pkg_idle_wakeups - s0.pkg_idle_wakeups)
                            agg_energy_nj += max(0, s1.total_energy_nj - s0.total_energy_nj)
                            agg_log_writes += max(0, s1.logical_writes_bytes - s0.logical_writes_bytes)
                            agg_phys_writes += max(0, s1.diskio_bytes_written - s0.diskio_bytes_written)
                        else:
                            agg_cpu_delta_ns += s1.total_cpu_ns
                            agg_wkups += s1.pkg_idle_wakeups
                            agg_energy_nj += s1.total_energy_nj
                            agg_log_writes += s1.logical_writes_bytes
                            agg_phys_writes += s1.diskio_bytes_written

                    idle_sample_parsed = (
                        parse_sample_output(sample_out_path.read_text(encoding="utf-8", errors="replace"))
                        if sample_out_path.is_file()
                        else None
                    )

                    idle_metrics = {
                        "window_s": round(dt_idle, 3),
                        "main_phys_footprint_mb": round(main_t1.phys_footprint_bytes / (1024**2), 2),
                        "main_peak_footprint_mb": round(main_t1.peak_footprint_bytes / (1024**2), 2),
                        "group_phys_footprint_mb": round(agg_footprint / (1024**2), 2),
                        "group_peak_footprint_mb": round(agg_peak / (1024**2), 2),
                        "group_process_count": len(group_t1),
                        "webkit_helper_count": len(webkit_procs),
                        "webkit_helpers": webkit_procs,
                        "main_idle_cpu_pct": round(main_idle_cpu_pct, 3),
                        "group_idle_cpu_pct": round((agg_cpu_delta_ns / 1e9) / dt_idle * 100.0, 3),
                        "main_thread_count": main_t1.thread_count,
                        "group_thread_count": agg_threads,
                        "main_idle_wakeups_per_s": round(main_pkg_wkups / dt_idle, 3),
                        "main_interrupt_wakeups_per_s": round(main_int_wkups / dt_idle, 3),
                        "group_idle_wakeups_per_s": round(agg_wkups / dt_idle, 3),
                        "main_idle_power_mw": round((main_energy_nj / 1e6) / dt_idle, 3),
                        "group_idle_power_mw": round((agg_energy_nj / 1e6) / dt_idle, 3),
                        "main_idle_logical_writes_kb": round(main_log_writes / 1024.0, 2),
                        "group_idle_logical_writes_kb": round(agg_log_writes / 1024.0, 2),
                        "group_idle_physical_writes_kb": round(agg_phys_writes / 1024.0, 2),
                        "projected_24h_idle_logical_writes_mb": round(
                            (agg_log_writes / dt_idle) * 86400.0 / (1024.0**2), 3
                        ),
                        "idle_sample_profile": idle_sample_parsed,
                    }

                # Warm hide -> unhide resume timing (2 cycles)
                if window_probe_bin is not None and proc.poll() is None:
                    for _ in range(2):
                        h_res = subprocess.run(
                            [str(window_probe_bin), "hide", str(proc.pid)],
                            capture_output=True,
                            text=True,
                            timeout=8,
                        )
                        if h_res.returncode != 0:
                            break
                        time.sleep(0.35)
                        s_before = telemetry.sample_pid(proc.pid)
                        u_res = subprocess.run(
                            [str(window_probe_bin), "unhide", str(proc.pid)],
                            capture_output=True,
                            text=True,
                            timeout=8,
                        )
                        time.sleep(0.15)
                        s_after = telemetry.sample_pid(proc.pid)
                        if u_res.returncode == 0:
                            try:
                                u_data = json.loads(u_res.stdout.strip())
                                if "elapsed_ms" in u_data:
                                    warm_resume_ms_list.append(float(u_data["elapsed_ms"]))
                            except Exception:
                                pass
                            if s_before is not None and s_after is not None:
                                warm_resume_cpu_ms_list.append(
                                    max(0.0, (s_after.total_cpu_ns - s_before.total_cpu_ns) / 1e6)
                                )

                # Optional `leaks` inspection on live idle process
                if not skip_leaks and Path("/usr/bin/leaks").is_file() and proc.poll() is None:
                    try:
                        lk = subprocess.run(
                            ["/usr/bin/leaks", "--quiet", str(proc.pid)],
                            capture_output=True,
                            text=True,
                            timeout=20,
                        )
                        combined = (lk.stdout or "") + "\n" + (lk.stderr or "")
                        m_lk = re.search(r"(\d+)\s+leaks?\s+for\s+\d+\s+total\s+leaked\s+bytes", combined)
                        if m_lk:
                            leaks_info = {"checked": True, "leaks_count": int(m_lk.group(1))}
                        elif lk.returncode == 0:
                            leaks_info = {"checked": True, "leaks_count": 0}
                        else:
                            leaks_info = {
                                "checked": False,
                                "leaks_count": None,
                                "note": combined.strip()[-180:],
                            }
                    except Exception as exc:
                        leaks_info = {"checked": False, "leaks_count": None, "note": str(exc)}
        finally:
            if idle_sample_proc is not None:
                terminate_process(idle_sample_proc, timeout=2.0)
            terminate_process(proc)

    # Dedicated 1-shot pre-main probe on `IELTSWorkbench` (isolated from uninstrumented launch timings)
    premain_env = _base_app_env({"IELTS_INITIAL_TAB": "dashboard", "DYLD_PRINT_STATISTICS": "1"})
    if premain_dylib is not None and premain_dylib.is_file():
        premain_env["DYLD_INSERT_LIBRARIES"] = str(premain_dylib)
    pm_proc = subprocess.Popen(
        [str(app_bin)],
        env=premain_env,
        cwd=str(REPO_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        if window_probe_bin is not None:
            subprocess.run(
                [str(window_probe_bin), "wait", str(pm_proc.pid), "8000"],
                capture_output=True,
                text=True,
                timeout=10,
            )
        else:
            time.sleep(0.5)
    finally:
        terminate_process(pm_proc)
        try:
            _, pm_stderr = pm_proc.communicate(timeout=2)
            dyld_stats = parse_dyld_statistics(pm_stderr)
        except Exception:
            pass

    # --- 2. Dashboard TTI (Single-Scene Batch Render to First Frame PNG) ---
    tti_gross_ms_list: list[float] = []
    for t_idx in range(2):
        tti_dir = work_dir / f"tti_run_{t_idx}"
        tti_dir.mkdir(parents=True, exist_ok=True)
        env = _base_app_env(
            {
                "IELTS_CAPTURE_DIR": str(tti_dir),
                "IELTS_CAPTURE_SCENES": "dashboard",
            }
        )
        t0 = time.perf_counter()
        res = subprocess.run(
            [str(app_bin)],
            env=env,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        if res.returncode == 0 and (tti_dir / "dashboard.png").is_file():
            tti_gross_ms_list.append(elapsed_ms)

    # Note: WorkbenchCaptureCoordinator sleeps 350ms + 400ms + 80ms = 830ms fixed harness settle in dashboard batch
    tti_net_ms_list = [max(1.0, v - 830.0) for v in tti_gross_ms_list]

    # --- 3. Active Multi-View Sweep (UI Responsiveness, Main-Thread Sample, CPU QoS, Disk I/O, Memory Growth) ---
    sweep_cycles = 2
    cycle_end_footprint_mb: list[float] = []
    sweep_wall_ms = 0.0
    sweep_cpu_ms = 0.0
    sweep_energy_mj = 0.0
    sweep_peak_mb = 0.0
    sweep_logical_writes_kb = 0.0
    sweep_physical_writes_kb = 0.0
    sweep_qos_ms: dict[str, float] = {}
    sweep_sample_parsed: dict[str, Any] = {}
    sweep_exit_ok = True

    sweep_dir = work_dir / "view_sweep"
    sweep_dir.mkdir(parents=True, exist_ok=True)
    repeated_scenes = sweep_scenes * sweep_cycles
    env_sweep = _base_app_env(
        {
            "IELTS_CAPTURE_DIR": str(sweep_dir),
            "IELTS_CAPTURE_SCENES": ",".join(repeated_scenes),
        }
    )
    t_sweep_start = time.perf_counter()
    sweep_proc = subprocess.Popen(
        [str(app_bin)],
        env=env_sweep,
        cwd=str(REPO_ROOT),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    sweep_sample_path = work_dir / "active_sweep.sample.txt"
    sweep_sampler: subprocess.Popen[Any] | None = None
    last_sample: ProcessSample | None = None
    footprint_timeline: list[tuple[float, float]] = []
    try:
        sample_started = False
        deadline = time.monotonic() + 90.0
        while time.monotonic() < deadline:
            if sweep_proc.poll() is not None:
                break
            s = telemetry.sample_pid(sweep_proc.pid)
            if s is not None:
                last_sample = s
                elapsed = time.perf_counter() - t_sweep_start
                footprint_timeline.append((elapsed, s.phys_footprint_bytes / (1024**2)))
                if not sample_started and elapsed >= 0.8 and Path("/usr/bin/sample").is_file():
                    sample_started = True
                    sample_dur = "2" if mode == "full" else "1"
                    sweep_sampler = subprocess.Popen(
                        ["/usr/bin/sample", str(sweep_proc.pid), sample_dur, "1", "-file", str(sweep_sample_path)],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
            time.sleep(0.1)

        if sweep_proc.poll() is None:
            sweep_exit_ok = False
            terminate_process(sweep_proc)
        else:
            sweep_exit_ok = sweep_proc.returncode == 0
    finally:
        if sweep_sampler is not None:
            try:
                sweep_sampler.wait(timeout=5)
            except subprocess.TimeoutExpired:
                sweep_sampler.kill()
                try:
                    sweep_sampler.wait(timeout=2)
                except Exception:
                    pass
        terminate_process(sweep_proc)

    sweep_wall_ms = (time.perf_counter() - t_sweep_start) * 1000.0
    if last_sample is not None:
        sweep_cpu_ms = round(last_sample.total_cpu_ns / 1e6, 2)
        sweep_energy_mj = round(last_sample.total_energy_nj / 1e6, 2)
        sweep_peak_mb = round(last_sample.peak_footprint_bytes / (1024**2), 2)
        sweep_logical_writes_kb = round(last_sample.logical_writes_bytes / 1024.0, 2)
        sweep_physical_writes_kb = round(last_sample.diskio_bytes_written / 1024.0, 2)
        sweep_qos_ms = {
            "user_interactive_ms": round(last_sample.qos_user_interactive_ns / 1e6, 2),
            "user_initiated_ms": round(last_sample.qos_user_initiated_ns / 1e6, 2),
            "default_ms": round(last_sample.qos_default_ns / 1e6, 2),
            "utility_ms": round(last_sample.qos_utility_ns / 1e6, 2),
            "background_ms": round(last_sample.qos_background_ns / 1e6, 2),
            "maintenance_ms": round(last_sample.qos_maintenance_ns / 1e6, 2),
        }

    # Approximate Cycle 1 end vs Cycle 2 end footprint from timeline midpoint vs end
    if len(footprint_timeline) >= 4:
        mid_idx = len(footprint_timeline) // 2
        cycle_end_footprint_mb = [
            round(footprint_timeline[mid_idx][1], 2),
            round(footprint_timeline[-1][1], 2),
        ]
    memory_growth_mb = (
        round(cycle_end_footprint_mb[-1] - cycle_end_footprint_mb[0], 2)
        if len(cycle_end_footprint_mb) >= 2
        else 0.0
    )

    if sweep_sample_path.is_file():
        sweep_sample_parsed = parse_sample_output(
            sweep_sample_path.read_text(encoding="utf-8", errors="replace")
        )

    # --- 4. Optional Practice Studio Multi-Process WebKit Memory Snapshot ---
    practice_metrics: dict[str, Any] = {"measured": False}
    if not skip_practice:
        pre_wk_practice = set(telemetry.discover_webkit_pids().keys())
        p_env = _base_app_env({"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1"})
        p_proc = subprocess.Popen(
            [str(app_bin)],
            env=p_env,
            cwd=str(REPO_ROOT),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            if window_probe_bin is not None:
                subprocess.run(
                    [str(window_probe_bin), "wait", str(p_proc.pid), "12000"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
            time.sleep(2.8 if mode == "full" else 2.0)
            if p_proc.poll() is None:
                pg = telemetry.sample_process_group(
                    p_proc.pid,
                    preexisting_webkit_pids=pre_wk_practice,
                )
                main_s = pg[p_proc.pid][1] if p_proc.pid in pg else telemetry.sample_pid(p_proc.pid)
                helpers = [
                    {
                        "pid": pid,
                        "comm": Path(comm).name,
                        "phys_footprint_mb": round(s.phys_footprint_bytes / (1024**2), 2),
                        "threads": s.thread_count,
                    }
                    for pid, (comm, s) in pg.items()
                    if pid != p_proc.pid
                ]
                total_fp = sum(s.phys_footprint_bytes for _, s in pg.values())
                total_peak = sum(s.peak_footprint_bytes for _, s in pg.values())
                practice_metrics = {
                    "measured": True,
                    "main_phys_footprint_mb": round(main_s.phys_footprint_bytes / (1024**2), 2) if main_s else None,
                    "group_phys_footprint_mb": round(total_fp / (1024**2), 2),
                    "group_peak_footprint_mb": round(total_peak / (1024**2), 2),
                    "group_process_count": len(pg),
                    "helper_process_count": len(helpers),
                    "helpers": helpers,
                }
        finally:
            terminate_process(p_proc)

    cold_first_ms = first_window_ms_list[0] if first_window_ms_list else None
    warm_launches = first_window_ms_list[1:] if len(first_window_ms_list) > 1 else first_window_ms_list

    return {
        "launch": {
            "trials": launch_trials,
            "first_window_ms_samples": [round(x, 2) for x in first_window_ms_list],
            "cold_first_window_ms": round(cold_first_ms, 2) if cold_first_ms is not None else None,
            "first_window_ms": summarize_samples(first_window_ms_list),
            "warm_restart_ms": summarize_samples(warm_launches),
            "launch_cpu_ms": summarize_samples(launch_cpu_ms_list),
            "dyld_pre_main": dyld_stats,
            "dashboard_tti_gross_ms": summarize_samples(tti_gross_ms_list),
            "dashboard_tti_net_ms": summarize_samples(tti_net_ms_list),
            "warm_resume_hide_unhide_ms": summarize_samples(warm_resume_ms_list),
            "warm_resume_cpu_burst_ms": summarize_samples(warm_resume_cpu_ms_list),
        },
        "idle": idle_metrics,
        "sweep": {
            "scenes_per_cycle": sweep_scenes,
            "cycles": sweep_cycles,
            "exit_ok": sweep_exit_ok,
            "wall_ms": round(sweep_wall_ms, 2),
            "cpu_ms": sweep_cpu_ms,
            "active_cpu_pct": round((sweep_cpu_ms / max(1.0, sweep_wall_ms)) * 100.0, 2),
            "energy_mj": sweep_energy_mj,
            "peak_phys_footprint_mb": sweep_peak_mb,
            "cycle_end_footprint_mb": cycle_end_footprint_mb,
            "memory_growth_mb_per_cycle": memory_growth_mb,
            "logical_writes_kb": sweep_logical_writes_kb,
            "physical_writes_kb": sweep_physical_writes_kb,
            "qos_cpu_breakdown": sweep_qos_ms,
            "sample_profile": sweep_sample_parsed,
        },
        "practice": practice_metrics,
        "leaks": leaks_info,
    }


def benchmark_stability_stress(
    *,
    cli_bin: Path,
    db_path: Path,
    iterations: int,
) -> dict[str, Any]:
    """Run a crash-free, hang-free rapid stress loop across CLI reads, writes, and parses."""
    failures: list[str] = []
    t0 = time.perf_counter()
    for i in range(iterations):
        cmd_choice = i % 4
        if cmd_choice == 0:
            proc, _ = _run_cli(cli_bin, ["dashboard-snapshot"], db_path=db_path, timeout=20.0)
        elif cmd_choice == 1:
            proc, _ = _run_cli(
                cli_bin,
                ["clip-list", "--db", str(db_path), "--mastered", "all", "--sort", "priority_first"],
                db_path=db_path,
                timeout=20.0,
            )
        elif cmd_choice == 2:
            proc, _ = _run_cli(
                cli_bin,
                ["review-switcher-inspect", "--db", str(db_path), "--segment", "reading"],
                db_path=db_path,
                timeout=20.0,
            )
        else:
            proc, _ = _run_cli(cli_bin, ["db-stats", "--db", str(db_path)], db_path=db_path, timeout=20.0)
        if proc.returncode != 0:
            failures.append(f"iter={i} rc={proc.returncode} err={proc.stderr.strip()[:120]}")

    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return {
        "iterations": iterations,
        "failures": len(failures),
        "failure_details": failures[:5],
        "elapsed_ms": round(elapsed_ms, 2),
        "crash_hang_free": len(failures) == 0,
    }


# ---------------------------------------------------------------------------
# Flat Comparable Metric Extraction & `--compare` Engine
# ---------------------------------------------------------------------------


def _add_metric(
    registry: dict[str, dict[str, Any]],
    key: str,
    value: float | int | None,
    *,
    unit: str,
    direction: str,
    dimension: str,
    label: str,
) -> None:
    if value is None:
        return
    if isinstance(value, float) and not math.isfinite(value):
        return
    registry[key] = {
        "value": round(float(value), 4),
        "unit": unit,
        "direction": direction,
        "dimension": dimension,
        "label": label,
    }


def extract_flat_metrics(report: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Build the canonical flat metric map used by `--compare` and Markdown summary tables."""
    m: dict[str, dict[str, Any]] = {}
    dims = report["dimensions"]

    # 1. Launch
    launch = dims.get("launch", {})
    _add_metric(m, "launch.cli_cold_invoke_ms", launch.get("cli_cold_invoke_ms", {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="CLI Cold Invoke (med)")
    _add_metric(m, "launch.cli_pre_main_ms", (launch.get("cli_dyld_stats") or {}).get("total_pre_main_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="CLI Pre-Main dyld")
    _add_metric(m, "launch.app_cold_first_window_ms", launch.get("app_cold_first_window_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="App Cold -> 1st Window")
    _add_metric(m, "launch.app_first_window_median_ms", (launch.get("app_first_window_ms") or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="App 1st Window (med)")
    _add_metric(m, "launch.app_warm_restart_ms", (launch.get("app_warm_restart_ms") or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="App Warm Restart (med)")
    _add_metric(m, "launch.app_dashboard_tti_net_ms", (launch.get("app_dashboard_tti_net_ms") or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="Dashboard TTI Net (med)")
    _add_metric(m, "launch.app_warm_resume_ms", (launch.get("app_warm_resume_hide_unhide_ms") or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="Warm Hide->Show Resume")
    _add_metric(m, "launch.app_launch_cpu_ms", (launch.get("app_launch_cpu_ms") or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="App Launch CPU Burst")
    _add_metric(m, "launch.app_pre_main_ms", (launch.get("app_dyld_pre_main") or {}).get("total_pre_main_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="1. Launch", label="App Pre-Main dyld")

    # 2. UI Responsiveness & Fluidity
    ui = dims.get("ui_responsiveness", {})
    cli_b = ui.get("cli_benchmarks", {})
    for b_key, b_label in (
        ("dashboard_snapshot", "Dashboard Snapshot"),
        ("study_clips_query", "Study Clips Query"),
        ("objective_set_assemble", "Objective Set Assemble"),
        ("writing_inline_diff", "Writing Inline Diff"),
    ):
        entry = cli_b.get(b_key) or {}
        _add_metric(m, f"ui.{b_key}_cold_us", entry.get("cold_us"), unit="us", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label=f"{b_label} Cold")
        _add_metric(m, f"ui.{b_key}_hot_us", entry.get("hot_us"), unit="us", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label=f"{b_label} Hot")
        _add_metric(m, f"ui.{b_key}_speedup_x", entry.get("speedup_x"), unit="x", direction=HIGHER_IS_BETTER, dimension="2. UI Resp", label=f"{b_label} Cache Speedup")

    ec = cli_b.get("error_classifier_batch") or {}
    _add_metric(m, "ui.error_classifier_batch_us", ec.get("cold_us"), unit="us", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label="Error Classifier (1k batch)")
    _add_metric(m, "ui.error_classifier_ops_s", ec.get("ops_per_sec"), unit="ops/s", direction=HIGHER_IS_BETTER, dimension="2. UI Resp", label="Error Classifier Throughput")

    fw = ui.get("feature_workloads_ms", {})
    for f_key, f_label in (
        ("clip_list_priority_filter", "Clip List Priority Filter/Sort"),
        ("review_switcher_writing", "Writing Switcher + Clips Match"),
        ("dictionary_parse_phrasal", "Local Dictionary Phrasal Parse"),
        ("capture_parse_listening", "Koolearn Listening Parse"),
        ("capture_richness_lookup", "Persisted Capture Richness"),
    ):
        _add_metric(m, f"ui.{f_key}_ms", (fw.get(f_key) or {}).get("median"), unit="ms", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label=f_label)

    sweep = ui.get("active_view_sweep") or {}
    _add_metric(m, "ui.view_sweep_wall_ms", sweep.get("wall_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label="Multi-View Render Sweep")
    _add_metric(m, "ui.main_thread_active_pct", (sweep.get("sample_profile") or {}).get("main_thread_active_pct"), unit="%", direction=LOWER_IS_BETTER, dimension="2. UI Resp", label="Sweep Main-Thread Active")

    # 3. Memory
    mem = dims.get("memory", {})
    _add_metric(m, "memory.dashboard_idle_main_mb", mem.get("dashboard_idle_main_phys_footprint_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Dashboard Idle Footprint (main)")
    _add_metric(m, "memory.dashboard_idle_group_mb", mem.get("dashboard_idle_group_phys_footprint_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Dashboard Idle Footprint (group)")
    _add_metric(m, "memory.dashboard_peak_mb", mem.get("dashboard_peak_phys_footprint_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Dashboard Peak Footprint")
    _add_metric(m, "memory.practice_group_mb", (mem.get("practice_process_group") or {}).get("group_phys_footprint_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Practice Group Footprint")
    _add_metric(m, "memory.sweep_peak_mb", mem.get("sweep_peak_phys_footprint_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Multi-View Sweep Peak")
    _add_metric(m, "memory.growth_mb_per_cycle", mem.get("memory_growth_mb_per_cycle"), unit="MB", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Sweep Memory Growth / Cycle")
    _add_metric(m, "memory.leaks_count", (mem.get("leaks") or {}).get("leaks_count"), unit="leaks", direction=LOWER_IS_BETTER, dimension="3. Memory", label="Detected Leaks (`leaks`)")

    # 4. CPU & Concurrency
    cpu = dims.get("cpu_concurrency", {})
    _add_metric(m, "cpu.dashboard_idle_main_pct", cpu.get("dashboard_idle_main_cpu_pct"), unit="%", direction=LOWER_IS_BETTER, dimension="4. CPU", label="Dashboard Idle CPU (main)")
    _add_metric(m, "cpu.dashboard_idle_group_pct", cpu.get("dashboard_idle_group_cpu_pct"), unit="%", direction=LOWER_IS_BETTER, dimension="4. CPU", label="Dashboard Idle CPU (group)")
    _add_metric(m, "cpu.dashboard_idle_threads", cpu.get("dashboard_idle_main_threads"), unit="threads", direction=LOWER_IS_BETTER, dimension="4. CPU", label="Dashboard Idle Threads")
    _add_metric(m, "cpu.active_sweep_cpu_ms", cpu.get("active_sweep_cpu_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="4. CPU", label="Active Sweep CPU Time")
    _add_metric(m, "cpu.concurrent_rw_ops_s", cpu.get("concurrent_rw_ops_per_sec"), unit="ops/s", direction=HIGHER_IS_BETTER, dimension="4. CPU", label="4R+1W Parallel Throughput")
    _add_metric(m, "cpu.concurrent_rw_busy_errors", cpu.get("concurrent_rw_busy_errors"), unit="errs", direction=LOWER_IS_BETTER, dimension="4. CPU", label="4R+1W SQLITE_BUSY Errors")

    # 5. Energy & Thermal
    energy = dims.get("energy_thermal", {})
    _add_metric(m, "energy.idle_wakeups_per_s", energy.get("dashboard_idle_group_wakeups_per_s"), unit="wkups/s", direction=LOWER_IS_BETTER, dimension="5. Energy", label="Dashboard Idle Wakeups/s")
    _add_metric(m, "energy.idle_power_mw", energy.get("dashboard_idle_group_power_mw"), unit="mW", direction=LOWER_IS_BETTER, dimension="5. Energy", label="Dashboard Idle HW Power")
    _add_metric(m, "energy.active_sweep_mj", energy.get("active_sweep_energy_mj"), unit="mJ", direction=LOWER_IS_BETTER, dimension="5. Energy", label="Active Sweep HW Energy")
    _add_metric(m, "energy.repeating_timer_sources", energy.get("repeating_timer_count"), unit="count", direction=LOWER_IS_BETTER, dimension="5. Energy", label="Repeating Timer Sources")
    _add_metric(m, "energy.mutation_observer_sources", energy.get("mutation_observer_count"), unit="count", direction=LOWER_IS_BETTER, dimension="5. Energy", label="WebKit MutationObservers")
    _add_metric(m, "energy.app_nap_blockers", energy.get("app_nap_blocker_count"), unit="count", direction=LOWER_IS_BETTER, dimension="5. Energy", label="App Nap Blockers")

    # 6. Disk I/O & Footprint
    disk = dims.get("disk_io_footprint", {})
    _add_metric(m, "disk.idle_logical_writes_kb", disk.get("dashboard_idle_logical_writes_kb"), unit="KB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="Idle Logical Writes")
    _add_metric(m, "disk.projected_24h_idle_writes_mb", disk.get("projected_24h_idle_logical_writes_mb"), unit="MB/24h", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="Projected 24h Idle Writes")
    _add_metric(m, "disk.sweep_logical_writes_kb", disk.get("active_sweep_logical_writes_kb"), unit="KB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="Active Sweep Logical Writes")
    _add_metric(m, "disk.sqlite_clip_insert_warm_us", (disk.get("sqlite_wal") or {}).get("clip_insert_warm_us", {}).get("median"), unit="us", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="SQLite Clip Insert (warm)")
    _add_metric(m, "disk.sqlite_40q_tx_warm_us", (disk.get("sqlite_wal") or {}).get("batch_40q_tx_warm_us", {}).get("median"), unit="us", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="SQLite 40-Q Batch TX (warm)")
    _add_metric(m, "disk.sqlite_wal_churn_kb", round(((disk.get("sqlite_wal") or {}).get("wal_bytes_churn", 0)) / 1024.0, 2), unit="KB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="SQLite WAL Write Churn")
    _add_metric(m, "disk.main_thread_sync_io_hits", disk.get("main_thread_sync_io_total_hits"), unit="hits", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="Main-Thread Sync I/O Audit")
    _add_metric(m, "disk.app_bundle_size_mb", disk.get("app_bundle_size_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="App Bundle Size (.app)")
    _add_metric(m, "disk.app_executable_size_mb", disk.get("app_executable_size_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="App Mach-O Executable")
    _add_metric(m, "disk.cli_executable_size_mb", disk.get("cli_executable_size_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="CLI Mach-O Executable")
    _add_metric(m, "disk.scaled_db_size_mb", disk.get("scaled_db_size_mb"), unit="MB", direction=LOWER_IS_BETTER, dimension="6. Disk/IO", label="Scaled Benchmark DB Size")

    # 7. Stability
    stab = dims.get("stability", {})
    _add_metric(m, "stability.stress_failures", stab.get("stress_loop_failures"), unit="fails", direction=LOWER_IS_BETTER, dimension="7. Stability", label="Stress Loop Failures")
    _add_metric(m, "stability.stress_elapsed_ms", stab.get("stress_loop_elapsed_ms"), unit="ms", direction=LOWER_IS_BETTER, dimension="7. Stability", label="Stability Stress Loop Time")

    return m


def compute_comparison(baseline_report: dict[str, Any], current_report: dict[str, Any]) -> list[dict[str, Any]]:
    """Compute exact speedup ratios (e.g. `12.4x`, `145.0x`) and % deltas between two reports."""
    base_metrics = baseline_report.get("metrics") or extract_flat_metrics(baseline_report)
    curr_metrics = current_report.get("metrics") or extract_flat_metrics(current_report)

    all_keys = list(dict.fromkeys([*base_metrics.keys(), *curr_metrics.keys()]))
    rows: list[dict[str, Any]] = []

    for key in all_keys:
        b = base_metrics.get(key)
        c = curr_metrics.get(key)
        if b is None or c is None:
            continue
        bv = float(b["value"])
        cv = float(c["value"])
        direction = c.get("direction", b.get("direction", LOWER_IS_BETTER))
        unit = c.get("unit", b.get("unit", ""))

        pct_delta: float | None = None
        if bv != 0.0:
            pct_delta = ((cv - bv) / abs(bv)) * 100.0
        elif cv == 0.0:
            pct_delta = 0.0

        # Compute speedup ratio (> 1.0 always means better) for non-negative metrics;
        # use signed directional comparison whenever either endpoint is negative.
        ratio: float | None = None
        if direction not in (LOWER_IS_BETTER, HIGHER_IS_BETTER):
            ratio_str = "—"
            status = "INFO"
        elif bv < 0.0 or cv < 0.0:
            diff = cv - bv
            eps = max(1e-6, 0.03 * max(abs(bv), abs(cv)))
            ratio_str = f"{diff:+.2f} {unit}".strip()
            if abs(diff) <= eps:
                status = "FLAT"
            elif (direction == LOWER_IS_BETTER and diff < 0.0) or (
                direction == HIGHER_IS_BETTER and diff > 0.0
            ):
                status = "IMPROVED"
            else:
                status = "REGRESSED"
        else:
            if direction == LOWER_IS_BETTER:
                if bv == 0.0 and cv == 0.0:
                    ratio = 1.0
                elif cv == 0.0 and bv > 0.0:
                    ratio = float("inf")
                elif bv == 0.0 and cv > 0.0:
                    ratio = 0.0
                else:
                    ratio = bv / cv
            else:  # HIGHER_IS_BETTER
                if bv == 0.0 and cv == 0.0:
                    ratio = 1.0
                elif bv == 0.0 and cv > 0.0:
                    ratio = float("inf")
                elif cv == 0.0 and bv > 0.0:
                    ratio = 0.0
                else:
                    ratio = cv / bv

            if math.isinf(ratio):
                ratio_str = "∞x"
                status = "IMPROVED"
            elif ratio >= 1.03:
                ratio_str = f"{ratio:.1f}x" if ratio >= 10.0 else f"{ratio:.2f}x"
                status = "IMPROVED"
            elif ratio <= 0.97:
                ratio_str = f"{ratio:.2f}x"
                status = "REGRESSED"
            else:
                ratio_str = f"{ratio:.2f}x"
                status = "FLAT"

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


def _fmt_val(val: float, unit: str) -> str:
    if unit in ("errs", "fails", "leaks", "hits", "count", "threads"):
        return f"{int(round(val))} {unit}"
    if abs(val) >= 1000:
        return f"{val:,.1f} {unit}"
    if abs(val) >= 10:
        return f"{val:.2f} {unit}"
    return f"{val:.3f} {unit}"


def render_markdown(report: dict[str, Any], comparison: list[dict[str, Any]] | None = None) -> str:
    meta = report["metadata"]
    lines: list[str] = [
        f"# IELTS Workbench 7-Dimension Performance Benchmark ({meta.get('label') or meta['git_commit_short']})",
        "",
        f"- **Timestamp (UTC)**: `{meta['timestamp_utc']}`",
        f"- **Git**: `{meta['git_branch']}@{meta['git_commit_short']}` (dirty=`{meta['git_dirty']}`)",
        f"- **Host**: `{meta['cpu_brand']}` ({meta['cpu_cores']} cores, {meta['memory_gb']} GB RAM), macOS `{meta['macos_version']}` (`{meta['machine']}`)",
        f"- **Build Config**: `{meta['build_config']}` (`app={meta['app_kind']}`, `cli={meta['cli_kind']}`)",
        f"- **Mode / Scale**: `mode={report['config']['mode']}`, `scale={report['config']['scale']}x`, `iterations={report['config']['iterations']}`",
        f"- **Thermal State**: `{meta['thermal_state']}`",
        f"- **Production DB Untouched**: `{report['dimensions']['stability']['prod_db_sha256_untouched']}`",
        "",
    ]

    if comparison:
        lines.extend(
            [
                "## Comparison vs Baseline",
                "",
                "| Dimension | Metric | Baseline | Current | Delta % | Speedup | Status |",
                "| --- | --- | ---: | ---: | ---: | ---: | --- |",
            ]
        )
        for row in comparison:
            delta_s = f"{row['delta_pct']:+.1f}%" if row["delta_pct"] is not None else "—"
            lines.append(
                f"| {row['dimension']} | {row['label']} | {_fmt_val(row['baseline'], row['unit'])} "
                f"| {_fmt_val(row['current'], row['unit'])} | {delta_s} | **{row['speedup_display']}** | {row['status']} |"
            )
        lines.append("")
    else:
        lines.extend(
            [
                "## 7-Dimension Quantitative Summary",
                "",
                "| Dimension | Metric | Measured Value |",
                "| --- | --- | ---: |",
            ]
        )
        for _, m in report["metrics"].items():
            lines.append(f"| {m['dimension']} | {m['label']} | **{_fmt_val(m['value'], m['unit'])}** |")
        lines.append("")

    # Static audit highlights
    energy = report["dimensions"]["energy_thermal"]
    disk = report["dimensions"]["disk_io_footprint"]
    stab = report["dimensions"]["stability"]
    lines.extend(
        [
            "## Integrity & Audit Notes",
            "",
            f"- **SQLite Integrity / Foreign Keys**: integrity=`{stab['sqlite_integrity_ok']}`, fk=`{stab['sqlite_fk_ok']}`, external_cache_invalidation=`{stab['external_cache_invalidation_ok']}`",
            f"- **App Nap Ready**: `{energy['app_nap_ready']}` (blockers=`{energy['app_nap_blocker_count']}`, repeating_timers=`{energy['repeating_timer_count']}`, web_mutation_observers=`{energy['mutation_observer_count']}`)",
            f"- **Main-Thread Sync I/O Audit Hits**: `{disk['main_thread_sync_io_total_hits']}`",
            f"- **Font Resources Footprint**: `{disk['font_resources_size_kb']} KB`",
            "",
        ]
    )

    sweep_profile = (report["dimensions"].get("ui_responsiveness", {}).get("active_view_sweep") or {}).get(
        "sample_profile"
    ) or {}
    top_syms = sweep_profile.get("top_active_symbols") or []
    if top_syms:
        lines.extend(["### Top Active Main-Thread Symbols (`sample`)", ""])
        for item in top_syms[:8]:
            lines.append(f"- `{item['samples']}` samples — `{item['symbol']}`")
        lines.append("")

    return "\n".join(lines)


def print_terminal_summary(report: dict[str, Any], comparison: list[dict[str, Any]] | None = None) -> None:
    meta = report["metadata"]
    print(
        f"\n=== IELTS Workbench 7-Dim Perf Benchmark [{meta['build_config']} | "
        f"{meta['git_branch']}@{meta['git_commit_short']} | scale={report['config']['scale']}x] ==="
    )
    if comparison:
        print(f"{'Dimension':14s} {'Metric':34s} {'Baseline':>15s} {'Current':>15s} {'Speedup':>10s}  {'Status'}")
        print("-" * 102)
        for r in comparison:
            print(
                f"{r['dimension']:14s} {r['label']:34s} "
                f"{_fmt_val(r['baseline'], r['unit']):>15s} "
                f"{_fmt_val(r['current'], r['unit']):>15s} "
                f"{r['speedup_display']:>10s}  {r['status']}"
            )
    else:
        print(f"{'Dimension':14s} {'Metric':36s} {'Value':>18s}")
        print("-" * 72)
        for m in report["metrics"].values():
            print(f"{m['dimension']:14s} {m['label']:36s} {_fmt_val(m['value'], m['unit']):>18s}")


# ---------------------------------------------------------------------------
# Main Orchestrator
# ---------------------------------------------------------------------------


def run_benchmark(args: argparse.Namespace) -> dict[str, Any]:
    prod_sha_before = sha256_file(PROD_DB_PATH)
    build_info: dict[str, Any] | None = None
    if args.build:
        build_info = build_products(args.config)

    bin_info = resolve_binaries(
        config=args.config,
        explicit_app=args.binary,
        explicit_cli=args.cli_binary,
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
        fixture_counts = build_scaled_benchmark_db(scaled_db, scale=args.scale)

        window_probe_bin: Path | None = None
        if args.mode != "cli-only":
            window_probe_bin = compile_native_window_probe(temp_root)
        premain_dylib = compile_premain_probe_dylib(temp_root)

        thermal = detect_thermal_state(window_probe_bin)
        meta = collect_host_metadata(bin_info, thermal)
        if args.label:
            meta["label"] = args.label
        if build_info:
            meta["build_info"] = build_info

        iterations = args.iterations if args.iterations is not None else (50 if args.mode == "full" else 25)
        cli_trials = 5 if args.mode == "full" else 3

        # Run CLI & Data benchmarks
        cli_data = benchmark_cli_and_data(
            cli_bin=bin_info["cli_binary"],
            db_path=scaled_db,
            iterations=iterations,
            cli_launch_trials=cli_trials,
            premain_dylib=premain_dylib,
        )

        # Run SQLite Disk/WAL write latency & churn benchmark
        sqlite_wal = benchmark_sqlite_disk_and_wal(temp_root, scaled_db)

        # Run GUI benchmarks if not cli-only
        gui_data: dict[str, Any] | None = None
        if args.mode != "cli-only" and bin_info["app_binary"] is not None:
            gui_data = benchmark_gui_launch_idle_and_sweep(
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

        # Run Stability stress loop
        stress_iters = 16 if args.mode == "full" else 8
        stability_stress = benchmark_stability_stress(
            cli_bin=bin_info["cli_binary"],
            db_path=scaled_db,
            iterations=stress_iters,
        )

        # Static audits (App Nap, timer/observer wakeup sources, MainActor sync I/O)
        static_audit = run_static_energy_and_io_audit(bin_info["app_bundle_dir"])

        # Binary, bundle, font, and DB footprint
        app_bin_size = bin_info["app_binary"].stat().st_size if bin_info["app_binary"] else 0
        cli_bin_size = bin_info["cli_binary"].stat().st_size if bin_info["cli_binary"] else 0
        bundle_size = directory_size_bytes(bin_info["app_bundle_dir"]) if bin_info["app_bundle_dir"] else 0
        fonts_size = directory_size_bytes(APP_SOURCES / "Views" / "Resources" / "Fonts")
        scaled_db_size = scaled_db.stat().st_size if scaled_db.is_file() else 0
        app_macho_segs = parse_macho_segments(bin_info["app_binary"]) if bin_info["app_binary"] else {}

        prod_sha_after = sha256_file(PROD_DB_PATH)
        prod_untouched = prod_sha_before == prod_sha_after

        bench_metrics = cli_data["bench"].get("benchmarks", {})
        rw_bench = bench_metrics.get("concurrent_rw_stress", {})
        gui_launch = (gui_data or {}).get("launch", {})
        gui_idle = (gui_data or {}).get("idle", {})
        gui_sweep = (gui_data or {}).get("sweep", {})

        report: dict[str, Any] = {
            "metadata": meta,
            "config": {
                "mode": args.mode,
                "scale": args.scale,
                "iterations": iterations,
                "fixture_counts": fixture_counts,
                "darwin_telemetry_available": telemetry.available,
            },
            "dimensions": {
                "launch": {
                    "cli_cold_invoke_ms": cli_data["cli_cold_invoke"],
                    "cli_dyld_stats": cli_data["cli_dyld_stats"],
                    "app_cold_first_window_ms": gui_launch.get("cold_first_window_ms"),
                    "app_first_window_ms": gui_launch.get("first_window_ms"),
                    "app_warm_restart_ms": gui_launch.get("warm_restart_ms"),
                    "app_launch_cpu_ms": gui_launch.get("launch_cpu_ms"),
                    "app_dyld_pre_main": gui_launch.get("dyld_pre_main"),
                    "app_dashboard_tti_gross_ms": gui_launch.get("dashboard_tti_gross_ms"),
                    "app_dashboard_tti_net_ms": gui_launch.get("dashboard_tti_net_ms"),
                    "app_warm_resume_hide_unhide_ms": gui_launch.get("warm_resume_hide_unhide_ms"),
                    "app_warm_resume_cpu_burst_ms": gui_launch.get("warm_resume_cpu_burst_ms"),
                },
                "ui_responsiveness": {
                    "cli_benchmarks": bench_metrics,
                    "feature_workloads_ms": cli_data["feature_workloads_ms"],
                    "active_view_sweep": gui_sweep if gui_data else None,
                },
                "memory": {
                    "dashboard_idle_main_phys_footprint_mb": gui_idle.get("main_phys_footprint_mb"),
                    "dashboard_idle_group_phys_footprint_mb": gui_idle.get("group_phys_footprint_mb"),
                    "dashboard_peak_phys_footprint_mb": gui_idle.get("main_peak_footprint_mb"),
                    "dashboard_webkit_helper_count": gui_idle.get("webkit_helper_count"),
                    "practice_process_group": (gui_data or {}).get("practice"),
                    "sweep_peak_phys_footprint_mb": gui_sweep.get("peak_phys_footprint_mb"),
                    "sweep_cycle_end_footprint_mb": gui_sweep.get("cycle_end_footprint_mb"),
                    "memory_growth_mb_per_cycle": gui_sweep.get("memory_growth_mb_per_cycle"),
                    "leaks": (gui_data or {}).get("leaks"),
                },
                "cpu_concurrency": {
                    "dashboard_idle_main_cpu_pct": gui_idle.get("main_idle_cpu_pct"),
                    "dashboard_idle_group_cpu_pct": gui_idle.get("group_idle_cpu_pct"),
                    "dashboard_idle_main_threads": gui_idle.get("main_thread_count"),
                    "dashboard_idle_group_threads": gui_idle.get("group_thread_count"),
                    "active_sweep_cpu_ms": gui_sweep.get("cpu_ms"),
                    "active_sweep_cpu_pct": gui_sweep.get("active_cpu_pct"),
                    "active_sweep_qos_breakdown": gui_sweep.get("qos_cpu_breakdown"),
                    "concurrent_rw_ops_per_sec": rw_bench.get("ops_per_sec"),
                    "concurrent_rw_busy_errors": rw_bench.get("busy_errors"),
                    "concurrent_rw_total_errors": rw_bench.get("errors"),
                },
                "energy_thermal": {
                    "dashboard_idle_main_wakeups_per_s": gui_idle.get("main_idle_wakeups_per_s"),
                    "dashboard_idle_group_wakeups_per_s": gui_idle.get("group_idle_wakeups_per_s"),
                    "dashboard_idle_interrupt_wakeups_per_s": gui_idle.get("main_interrupt_wakeups_per_s"),
                    "dashboard_idle_main_power_mw": gui_idle.get("main_idle_power_mw"),
                    "dashboard_idle_group_power_mw": gui_idle.get("group_idle_power_mw"),
                    "active_sweep_energy_mj": gui_sweep.get("energy_mj"),
                    "thermal": thermal,
                    "app_nap_ready": static_audit["app_nap_ready"],
                    "app_nap_blocker_count": static_audit["app_nap_blocker_count"],
                    "app_nap_blocker_hits": static_audit["app_nap_blocker_hits"],
                    "repeating_timer_count": static_audit["repeating_timer_count"],
                    "repeating_timer_sources": static_audit["repeating_timer_sources"],
                    "mutation_observer_count": static_audit["mutation_observer_count"],
                    "mutation_observer_sources": static_audit["mutation_observer_sources"],
                },
                "disk_io_footprint": {
                    "dashboard_idle_logical_writes_kb": gui_idle.get("group_idle_logical_writes_kb"),
                    "dashboard_idle_physical_writes_kb": gui_idle.get("group_idle_physical_writes_kb"),
                    "projected_24h_idle_logical_writes_mb": gui_idle.get("projected_24h_idle_logical_writes_mb"),
                    "active_sweep_logical_writes_kb": gui_sweep.get("logical_writes_kb"),
                    "active_sweep_physical_writes_kb": gui_sweep.get("physical_writes_kb"),
                    "sqlite_wal": sqlite_wal,
                    "main_thread_sync_io_total_hits": static_audit["main_thread_sync_io_total_hits"],
                    "sync_main_thread_db_mutations": static_audit["sync_main_thread_db_mutations"],
                    "sync_main_thread_file_io_hits": static_audit["sync_main_thread_file_io_hits"],
                    "app_bundle_size_mb": round(bundle_size / (1024**2), 3) if bundle_size > 0 else None,
                    "app_executable_size_mb": round(app_bin_size / (1024**2), 3) if app_bin_size > 0 else None,
                    "cli_executable_size_mb": round(cli_bin_size / (1024**2), 3) if cli_bin_size > 0 else None,
                    "app_macho_segments_bytes": app_macho_segs,
                    "font_resources_size_kb": round(fonts_size / 1024.0, 2),
                    "scaled_db_size_mb": round(scaled_db_size / (1024**2), 3),
                },
                "stability": {
                    "stress_loop_iterations": stability_stress["iterations"],
                    "stress_loop_failures": stability_stress["failures"],
                    "stress_loop_elapsed_ms": stability_stress["elapsed_ms"],
                    "stress_loop_crash_hang_free": stability_stress["crash_hang_free"],
                    "sweep_exit_ok": gui_sweep.get("exit_ok") if gui_data else None,
                    "sqlite_integrity_ok": sqlite_wal["integrity_ok"],
                    "sqlite_fk_ok": sqlite_wal["foreign_key_ok"],
                    "external_cache_invalidation_ok": bool(
                        cli_data["bench"].get("external_cache_invalidation_verified")
                    ),
                    "prod_db_sha256_untouched": prod_untouched,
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
        help="Benchmark depth: 'full' (all 7 dims + GUI + sample + leaks), 'quick' (fast 7-dim), or 'cli-only' (headless Data/CLI/SQLite/Static).",
    )
    parser.add_argument(
        "--config",
        choices=("auto", "release", "debug"),
        default="auto",
        help="Binary configuration to benchmark (default: auto, preferring Release over Debug).",
    )
    parser.add_argument(
        "--build",
        action="store_true",
        help="Build binaries cleanly for --config before running benchmarks.",
    )
    parser.add_argument(
        "--scale",
        type=int,
        default=1,
        help="Synthetic DB scale factor (1 = 60 logs / 2k items / 500 clips; 10 = 600 logs / 20k items / 5k clips).",
    )
    parser.add_argument(
        "--iterations",
        type=int,
        default=None,
        help="Inner iteration count passed to `ielts-cli bench` (default: 50 for full, 25 for quick).",
    )
    parser.add_argument(
        "--label",
        default="",
        help="Optional label stored in report metadata (e.g. 'baseline-98a164f' or 'stage3-opt').",
    )
    parser.add_argument(
        "--binary",
        type=Path,
        default=None,
        help="Explicit path to IELTSWorkbench executable or .app bundle.",
    )
    parser.add_argument(
        "--cli-binary",
        type=Path,
        default=None,
        help="Explicit path to ielts-cli executable.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
        help="Write structured JSON benchmark report to this path.",
    )
    parser.add_argument(
        "--markdown",
        type=Path,
        default=None,
        help="Write Markdown benchmark report (or comparison report when --compare is set) to this path.",
    )
    parser.add_argument(
        "--compare",
        type=Path,
        default=None,
        help="Baseline JSON report to compare against (prints exact speedup ratios like 12.4x, 145.0x).",
    )
    parser.add_argument(
        "--against",
        type=Path,
        default=None,
        help="Optional candidate JSON report for offline comparison with --compare (skips executing benchmarks).",
    )
    parser.add_argument(
        "--skip-practice",
        action="store_true",
        help="Skip live Practice WKWebView multi-process memory snapshot.",
    )
    parser.add_argument(
        "--skip-leaks",
        action="store_true",
        help="Skip `/usr/bin/leaks` inspection on live app process.",
    )
    parser.add_argument(
        "--keep-temp",
        action="store_true",
        help="Keep temporary benchmark directory on exit for debugging.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    # Offline comparison mode (`--compare base.json --against cand.json`)
    if args.against is not None:
        if args.compare is None:
            parser.error("--against requires --compare <baseline.json>")
        base_report = json.loads(args.compare.expanduser().resolve().read_text(encoding="utf-8"))
        cand_report = json.loads(args.against.expanduser().resolve().read_text(encoding="utf-8"))
        comparison = compute_comparison(base_report, cand_report)
        print_terminal_summary(cand_report, comparison)
        if args.output is not None:
            out_p = args.output.expanduser().resolve()
            out_p.parent.mkdir(parents=True, exist_ok=True)
            out_p.write_text(
                json.dumps({"baseline": base_report["metadata"], "current": cand_report["metadata"], "comparison": comparison}, ensure_ascii=False, indent=2),
                encoding="utf-8",
            )
        if args.markdown is not None:
            md_p = args.markdown.expanduser().resolve()
            md_p.parent.mkdir(parents=True, exist_ok=True)
            md_p.write_text(render_markdown(cand_report, comparison), encoding="utf-8")
        return 0

    report = run_benchmark(args)
    comparison: list[dict[str, Any]] | None = None
    if args.compare is not None:
        baseline_path = args.compare.expanduser().resolve()
        baseline_report = json.loads(baseline_path.read_text(encoding="utf-8"))
        comparison = compute_comparison(baseline_report, report)
        report["comparison_vs_baseline"] = {
            "baseline_path": str(baseline_path),
            "baseline_commit": baseline_report.get("metadata", {}).get("git_commit_short"),
            "rows": comparison,
        }

    print_terminal_summary(report, comparison)

    if args.output is not None:
        out_path = args.output.expanduser().resolve()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\nJSON report written to: {out_path}")

    if args.markdown is not None:
        md_path = args.markdown.expanduser().resolve()
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_path.write_text(render_markdown(report, comparison), encoding="utf-8")
        print(f"Markdown report written to: {md_path}")

    stab = report["dimensions"]["stability"]
    ok = (
        stab["stress_loop_failures"] == 0
        and stab["sqlite_integrity_ok"]
        and stab["sqlite_fk_ok"]
        and stab["external_cache_invalidation_ok"]
        and stab["prod_db_sha256_untouched"]
    )
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
