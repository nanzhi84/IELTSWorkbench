#!/usr/bin/env python3
"""Shared plumbing for IELTS Workbench build, capture, benchmark, and maintenance scripts."""
from __future__ import annotations

import os
import plistlib
import subprocess
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"

STALE_APP_ENV_KEYS: tuple[str, ...] = (
    "IELTS_CAPTURE_DIR",
    "IELTS_CAPTURE_SCENES",
    "IELTS_INITIAL_TAB",
    "IELTS_INITIAL_REVIEW",
    "IELTS_INITIAL_CLIPS_SPRINT",
    "IELTS_INITIAL_MENU_DEBUG",
    "IELTS_DASHBOARD_SKILL",
    "IELTS_PREVIEW_CLIP_POPOVER",
    "IELTS_PREVIEW_CAPTURE_FIXTURE",
    "IELTS_MENU_DEBUG",
    "IELTS_OBS_SMOKE",
    "IELTS_CAPTURE_SPEAKING_TURN_INDEX",
    "IELTS_CAPTURE_SPEAKING_AUTOPLAY",
)


class StaleBinaryError(RuntimeError):
    """Raised when a packaged .app bundle's IELTSGitSHA does not match current git HEAD."""


WINDOW_PROBE_SWIFT = r"""
import AppKit
import CoreGraphics
import Foundation

func printJSON(_ payload: [String: Any], fallback: String) {
    if let data = try? JSONSerialization.data(withJSONObject: payload),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    } else {
        print(fallback)
    }
}

func collectWindows(pid: Int32, minW: Double, minH: Double) -> [[String: Any]] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    var windows: [[String: Any]] = []
    for info in (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []) {
        guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
              (info[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.01,
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double, let y = bounds["Y"] as? Double,
              let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double,
              w >= minW, h >= minH
        else { continue }
        windows.append([
            "wid": info[kCGWindowNumber as String] as? Int ?? 0,
            "layer": info[kCGWindowLayer as String] as? Int ?? 0,
            "x": Int(x.rounded()), "y": Int(y.rounded()),
            "w": Int(w.rounded()), "h": Int(h.rounded()),
            "title": info[kCGWindowName as String] as? String ?? "",
        ])
    }
    return windows
}

func findMainWindow(pid: Int32) -> [String: Any]? {
    return collectWindows(pid: pid, minW: 600, minH: 400).first
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: window_probe (--preflight | thermal [0] | [list] <pid> [--activate] | wait <pid> [timeout_ms] | hide <pid> | unhide <pid>)\n", stderr)
    exit(2)
}

let mode = args[1]

if mode == "--preflight" {
    let hasAccess = CGPreflightScreenCaptureAccess()
    let mainDisplay = CGMainDisplayID()
    let bounds = CGDisplayBounds(mainDisplay)
    let hasDisplay = mainDisplay != 0 && bounds.width > 0 && bounds.height > 0
    let sessionDict = CGSessionCopyCurrentDictionary() as? [String: Any]
    let guiSession = sessionDict != nil
    let onConsole = (sessionDict?[kCGSessionOnConsoleKey as String] as? Bool) ?? false
    let screenLocked = (sessionDict?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    let onscreenCount = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).count
    printJSON([
        "screen_capture_access": hasAccess,
        "has_display": hasDisplay,
        "display_width": Int(bounds.width.rounded()),
        "display_height": Int(bounds.height.rounded()),
        "gui_session": guiSession,
        "on_console": onConsole,
        "screen_locked": screenLocked,
        "onscreen_window_count": onscreenCount,
    ], fallback: "{\"screen_capture_access\":false,\"has_display\":false,\"gui_session\":false}")
    exit(0)
}

if mode == "thermal" {
    let labels: [ProcessInfo.ThermalState: String] = [
        .nominal: "nominal", .fair: "fair", .serious: "serious", .critical: "critical",
    ]
    print(labels[ProcessInfo.processInfo.thermalState] ?? "unknown")
    exit(0)
}

if mode == "wait" || mode == "hide" || mode == "unhide" {
    guard args.count >= 3, let targetPID = Int32(args[2]) else {
        fputs("Invalid pid\n", stderr)
        exit(2)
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
                printJSON([
                    "found": true,
                    "uptime_ms": Double(DispatchTime.now().uptimeNanoseconds) / 1e6,
                    "window": win,
                ], fallback: "{\"found\":true}")
                exit(0)
            }
            usleep(10_000)
        }
        print("{\"found\":false,\"timeout\":true}")
        exit(1)
    }

    guard let app = NSRunningApplication(processIdentifier: targetPID) else {
        print("{\"ok\":false,\"error\":\"no_running_app\"}")
        exit(1)
    }
    let startNs = DispatchTime.now().uptimeNanoseconds
    let ok = (mode == "hide") ? app.hide() : (app.unhide() || app.activate(options: [.activateAllWindows]))
    let deadline = startNs + 5_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        let visible = findMainWindow(pid: targetPID) != nil
        if (mode == "hide" && !visible) || (mode == "unhide" && visible) {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
            print(String(format: "{\"ok\":%@,\"elapsed_ms\":%.3f}", ok ? "true" : "false", elapsedMs))
            exit(0)
        }
        usleep(5_000)
    }
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
    print(String(format: "{\"ok\":false,\"elapsed_ms\":%.3f,\"timeout\":true}", elapsedMs))
    exit(1)
}

let pidArgIndex = (mode == "list") ? 2 : 1
guard args.count > pidArgIndex, let targetPID = Int32(args[pidArgIndex]) else {
    fputs("Usage: window_probe (--preflight | [list] <pid> [--activate])\n", stderr)
    exit(2)
}
if args.contains("--activate"), let app = NSRunningApplication(processIdentifier: targetPID) {
    app.activate(options: [.activateAllWindows])
}

let hasAccess = CGPreflightScreenCaptureAccess()
let windows = collectWindows(pid: targetPID, minW: 80, minH: 60)
printJSON(["screen_capture_access": hasAccess, "windows": windows], fallback: "{\"screen_capture_access\":false,\"windows\":[]}")
"""


def collect_git_metadata(repo_root: Path = REPO_ROOT) -> dict[str, Any]:
    def _git_out(args: list[str]) -> str:
        try:
            res = subprocess.run(["git", *args], cwd=str(repo_root), capture_output=True, text=True, timeout=5)
            return res.stdout.strip() if res.returncode == 0 else ""
        except Exception:
            return ""

    commit = _git_out(["rev-parse", "HEAD"])
    commit_short = _git_out(["rev-parse", "--short=12", "HEAD"])
    branch = _git_out(["rev-parse", "--abbrev-ref", "HEAD"])
    dirty = bool(_git_out(["status", "--porcelain"]))
    return {
        "git_commit": commit or "unknown",
        "git_commit_short": commit_short or (commit[:12] if commit else "unknown"),
        "git_branch": branch or "unknown",
        "git_dirty": dirty,
    }


def strip_stale_app_env(base_env: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    for key in STALE_APP_ENV_KEYS:
        env.pop(key, None)
    return env


def path_size_bytes(path: Path, *, skip_root_symlink: bool = False) -> int:
    if (skip_root_symlink and path.is_symlink()) or not path.exists():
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


def app_bundle_dir_for_binary(binary_or_bundle: Path) -> Path | None:
    resolved = binary_or_bundle.expanduser().resolve()
    if resolved.suffix == ".app" and resolved.is_dir():
        return resolved
    if len(resolved.parts) >= 3 and resolved.parts[-3:-1] == ("Contents", "MacOS") and resolved.parents[2].suffix == ".app":
        return resolved.parents[2]
    return None


def read_app_bundle_git_sha(binary_or_bundle: Path) -> str | None:
    bundle_dir = app_bundle_dir_for_binary(binary_or_bundle)
    if bundle_dir is None:
        return None
    plist_path = bundle_dir / "Contents" / "Info.plist"
    if not plist_path.is_file():
        return None
    try:
        data = plistlib.loads(plist_path.read_bytes())
    except Exception:
        return None
    raw = data.get("IELTSGitSHA")
    if isinstance(raw, str) and raw.strip():
        return raw.strip()
    return None


def check_binary_freshness(
    binary_path: Path,
    *,
    repo_root: Path = REPO_ROOT,
    allow_stale: bool = False,
) -> dict[str, Any]:
    bundle_sha = read_app_bundle_git_sha(binary_path)
    git_meta = collect_git_metadata(repo_root)
    head_full = str(git_meta.get("git_commit") or "unknown")
    head_short = str(git_meta.get("git_commit_short") or "unknown")

    info: dict[str, Any] = {
        "checked": False,
        "fresh": True,
        "stale": False,
        "allowed_stale": bool(allow_stale),
        "bundle_git_sha": bundle_sha,
        "repo_git_sha": head_short,
        "repo_git_dirty": bool(git_meta.get("git_dirty", False)),
        "binary_path": str(binary_path),
        "reason": "",
    }
    if not bundle_sha:
        info["reason"] = "No .app Info.plist IELTSGitSHA metadata found (non-bundle binary)."
        return info

    info["checked"] = True
    if head_full == "unknown" or bundle_sha == "unknown":
        info["reason"] = f"Cannot compare git SHA (bundle={bundle_sha}, head={head_short})."
        return info

    bundle_base = bundle_sha.removesuffix("-dirty")
    matches = bool(bundle_base) and (
        head_full.startswith(bundle_base)
        or bundle_base.startswith(head_short)
        or bundle_base == head_short
    )
    if matches:
        return info

    info["fresh"] = False
    info["stale"] = True
    info["reason"] = (
        f"Stale app bundle: {binary_path} was built from IELTSGitSHA='{bundle_sha}', "
        f"but repository HEAD is '{head_short}'. Rebuild with 'bash app/scripts/build_app.sh' "
        "or pass '--allow-stale' to run against the older bundle."
    )
    if not allow_stale:
        raise StaleBinaryError(info["reason"])
    return info


def _check_executable(path: Path) -> Path | None:
    resolved = path.expanduser()
    if resolved.suffix == ".app":
        resolved = resolved / "Contents" / "MacOS" / "IELTSWorkbench"
    resolved = resolved.resolve()
    return resolved if (resolved.is_file() and os.access(resolved, os.X_OK)) else None


def resolve_app_binary(
    explicit: Path | None = None,
    *,
    config: str = "auto",
    repo_root: Path = REPO_ROOT,
    check_freshness: bool = True,
    allow_stale: bool = False,
) -> Path:
    if explicit is not None:
        found = _check_executable(explicit)
        if found is None:
            raise FileNotFoundError(f"App binary not found or not executable: {explicit}")
        if check_freshness:
            check_binary_freshness(found, repo_root=repo_root, allow_stale=allow_stale)
        return found

    app_dir = repo_root / "app"
    candidates: list[Path] = []
    if config in ("auto", "release"):
        candidates.extend([
            repo_root / "dist" / "IELTSWorkbench.app" / "Contents" / "MacOS" / "IELTSWorkbench",
            app_dir / ".build" / "release" / "IELTSWorkbench",
        ])
    if config in ("auto", "debug"):
        candidates.append(app_dir / ".build" / "debug" / "IELTSWorkbench")

    for cand in candidates:
        found = _check_executable(cand)
        if found is not None:
            if check_freshness:
                check_binary_freshness(found, repo_root=repo_root, allow_stale=allow_stale)
            return found

    raise FileNotFoundError("No built IELTSWorkbench binary found. Checked:\n  " + "\n  ".join(map(str, candidates)))


def resolve_workbench_binaries(
    *,
    config: str = "auto",
    explicit_app: Path | None = None,
    explicit_cli: Path | None = None,
    repo_root: Path = REPO_ROOT,
    check_app_freshness: bool = False,
    allow_stale: bool = False,
) -> dict[str, Any]:
    app_dir = repo_root / "app"

    def _pick(explicit: Path | None, candidates: list[tuple[str, Path]], label: str) -> tuple[Path | None, str]:
        if explicit is not None:
            found = _check_executable(explicit)
            if found is None:
                raise FileNotFoundError(f"{label} binary not found or not executable: {explicit}")
            return found, "explicit"
        for kind, cand in candidates:
            found = _check_executable(cand)
            if found is not None:
                return found, kind
        return None, "missing"

    app_cands: list[tuple[str, Path]] = []
    cli_cands: list[tuple[str, Path]] = []
    if config in ("auto", "release"):
        app_cands.extend([
            ("release_bundle", repo_root / "dist" / "IELTSWorkbench.app" / "Contents" / "MacOS" / "IELTSWorkbench"),
            ("release", app_dir / ".build" / "release" / "IELTSWorkbench"),
        ])
        cli_cands.append(("release", app_dir / ".build" / "release" / "ielts-cli"))
    if config in ("auto", "debug"):
        app_cands.append(("debug", app_dir / ".build" / "debug" / "IELTSWorkbench"))
        cli_cands.append(("debug", app_dir / ".build" / "debug" / "ielts-cli"))

    app_bin, app_kind = _pick(explicit_app, app_cands, "App")
    cli_bin, cli_kind = _pick(explicit_cli, cli_cands, "CLI")
    app_bundle_dir = app_bundle_dir_for_binary(app_bin) if app_bin is not None else None
    app_freshness = (
        check_binary_freshness(app_bin, repo_root=repo_root, allow_stale=allow_stale)
        if (check_app_freshness and app_bin is not None)
        else None
    )
    detected = next((cfg for cfg in ("release", "debug") if any(cfg in k for k in (cli_kind, app_kind))), "unknown")
    return {
        "requested_config": config,
        "detected_config": detected,
        "app_binary": app_bin,
        "app_kind": app_kind,
        "app_bundle_dir": app_bundle_dir,
        "app_freshness": app_freshness,
        "cli_binary": cli_bin,
        "cli_kind": cli_kind,
    }


def write_window_probe_script(work_dir: Path, filename: str = "window_probe.swift") -> Path:
    work_dir.mkdir(parents=True, exist_ok=True)
    probe_path = work_dir / filename
    probe_path.write_text(WINDOW_PROBE_SWIFT, encoding="utf-8")
    return probe_path


def compile_window_probe(work_dir: Path, filename: str = "window_probe", timeout: float = 30.0) -> Path | None:
    src = write_window_probe_script(work_dir, f"{filename}.swift")
    out = work_dir / filename
    res = subprocess.run(
        ["/usr/bin/swiftc", "-O", str(src), "-o", str(out)],
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return out if (res.returncode == 0 and out.is_file()) else None
