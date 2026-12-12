#!/usr/bin/env python3
"""Safe, non-destructive workspace pruner for IELTS Workbench.

Prunes:
  1. Stale runs inside artifacts/ (keeping the latest N entries by mtime).
  2. Empty subdirectories inside work/.
  3. Orphan .pyc files inside tests/__pycache__/ whose corresponding tests/<module>.py no longer exists.

HARD INVARIANT: Strictly NEVER touches data/ (data/ielts.db*, data/attachments/, data/backups/).
Defaults to --dry-run; pass --apply to actually delete matched targets.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import time
from pathlib import Path
from typing import Any

_SCRIPTS_DIR = Path(__file__).resolve().parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

from _common import REPO_ROOT


def _assert_safe_prune_target(target: Path, repo_root: Path) -> None:
    resolved_root = repo_root.resolve()
    # Do not follow symlinks at the leaf itself when checking parent containment
    parent_resolved = target.parent.resolve()
    candidate = parent_resolved / target.name

    data_root = (resolved_root / "data").resolve()
    if candidate == data_root or candidate.is_relative_to(data_root):
        raise ValueError(f"Refusing to touch protected data/ path: {candidate}")

    allowed_roots = (
        (resolved_root / "artifacts").resolve(),
        (resolved_root / "work").resolve(),
        (resolved_root / "tests" / "__pycache__").resolve(),
        (resolved_root / "app" / ".build" / "pytest-swift-cache").resolve(),
    )
    if not any(candidate != root and candidate.is_relative_to(root) for root in allowed_roots):
        raise ValueError(f"Refusing to prune path outside allowed roots: {candidate}")

    if candidate.name == ".gitkeep":
        raise ValueError(f"Refusing to delete .gitkeep: {candidate}")


def _entry_size_bytes(path: Path) -> int:
    if path.is_symlink() or not path.exists():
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


def find_stale_artifacts(repo_root: Path, *, keep_latest: int = 5) -> list[Path]:
    artifacts_dir = repo_root / "artifacts"
    if not artifacts_dir.is_dir():
        return []
    keep_n = max(0, int(keep_latest))
    entries = [p for p in artifacts_dir.iterdir() if p.name != ".gitkeep"]
    entries.sort(key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)
    stale = entries[keep_n:]
    for p in stale:
        _assert_safe_prune_target(p, repo_root)
    return stale


def find_empty_work_dirs(repo_root: Path) -> list[Path]:
    work_dir = repo_root / "work"
    if not work_dir.is_dir():
        return []

    planned: set[Path] = set()
    ordered: list[Path] = []
    # Walk bottom-up so parent directories that only contain empty child directories are also detected.
    for root_str, dirnames, filenames in os.walk(work_dir, topdown=False):
        current = Path(root_str)
        if current.resolve() == work_dir.resolve():
            continue
        if filenames:
            continue
        remaining_children = [
            (current / d).resolve()
            for d in dirnames
            if (current / d).resolve() not in planned
        ]
        if not remaining_children:
            _assert_safe_prune_target(current, repo_root)
            planned.add(current.resolve())
            ordered.append(current)
    return ordered


def find_orphan_test_pyc(repo_root: Path) -> list[Path]:
    tests_dir = repo_root / "tests"
    pycache_dir = tests_dir / "__pycache__"
    if not pycache_dir.is_dir():
        return []

    orphans: list[Path] = []
    for entry in sorted(pycache_dir.glob("*.pyc")):
        if not entry.is_file():
            continue
        # Standard CPython tag format: <module>.cpython-312.pyc or <module>.cpython-312-pytest-8.3.0.pyc
        module_stem = entry.name.split(".", 1)[0]
        source_py = tests_dir / f"{module_stem}.py"
        if not source_py.is_file():
            _assert_safe_prune_target(entry, repo_root)
            orphans.append(entry)
    return orphans


def find_stale_swift_test_cache(
    repo_root: Path,
    *,
    max_entries: int = 128,
    max_age_days: float = 7.0,
) -> list[Path]:
    cache_dir = repo_root / "app" / ".build" / "pytest-swift-cache"
    if not cache_dir.is_dir():
        return []
    entries = [p for p in cache_dir.iterdir() if p.is_file() and p.name != ".gitkeep"]
    entries.sort(key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)
    cutoff = time.time() - max(0.0, float(max_age_days)) * 86400.0
    keep_n = max(0, int(max_entries))
    stale: list[Path] = []
    for idx, entry in enumerate(entries):
        try:
            is_old = entry.stat().st_mtime < cutoff
        except OSError:
            continue
        if idx >= keep_n or is_old:
            _assert_safe_prune_target(entry, repo_root)
            stale.append(entry)
    return stale


def prune_workspace(
    *,
    repo_root: Path = REPO_ROOT,
    keep_artifacts: int = 5,
    apply: bool = False,
) -> dict[str, Any]:
    resolved_root = repo_root.resolve()
    stale_artifacts = find_stale_artifacts(resolved_root, keep_latest=keep_artifacts)
    empty_work_dirs = find_empty_work_dirs(resolved_root)
    orphan_pyc = find_orphan_test_pyc(resolved_root)
    stale_swift_cache = find_stale_swift_test_cache(resolved_root)

    reclaimable_bytes = sum(_entry_size_bytes(p) for p in (*stale_artifacts, *orphan_pyc, *stale_swift_cache))
    deleted: list[str] = []
    errors: list[str] = []

    if apply:
        for target in stale_artifacts:
            _assert_safe_prune_target(target, resolved_root)
            try:
                if target.is_dir() and not target.is_symlink():
                    shutil.rmtree(target)
                else:
                    target.unlink(missing_ok=True)
                deleted.append(str(target.relative_to(resolved_root)))
            except OSError as exc:
                errors.append(f"{target}: {exc}")

        for target in empty_work_dirs:
            _assert_safe_prune_target(target, resolved_root)
            try:
                if target.is_dir():
                    target.rmdir()
                    deleted.append(str(target.relative_to(resolved_root)))
            except OSError as exc:
                errors.append(f"{target}: {exc}")

        for target in (*orphan_pyc, *stale_swift_cache):
            _assert_safe_prune_target(target, resolved_root)
            try:
                target.unlink(missing_ok=True)
                deleted.append(str(target.relative_to(resolved_root)))
            except OSError as exc:
                errors.append(f"{target}: {exc}")

    return {
        "repo_root": str(resolved_root),
        "mode": "apply" if apply else "dry_run",
        "keep_artifacts": max(0, int(keep_artifacts)),
        "data_protected": True,
        "stale_artifacts": [str(p.relative_to(resolved_root)) for p in stale_artifacts],
        "empty_work_dirs": [str(p.relative_to(resolved_root)) for p in empty_work_dirs],
        "orphan_test_pyc": [str(p.relative_to(resolved_root)) for p in orphan_pyc],
        "stale_swift_cache": [str(p.relative_to(resolved_root)) for p in stale_swift_cache],
        "candidate_count": len(stale_artifacts) + len(empty_work_dirs) + len(orphan_pyc) + len(stale_swift_cache),
        "reclaimable_bytes": reclaimable_bytes,
        "deleted": deleted,
        "errors": errors,
    }


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Safely prune stale artifacts/, empty work/ directories, and orphan tests/__pycache__/*.pyc (never touches data/).",
    )
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument("--dry-run", action="store_true", help="Preview prune targets without deleting anything (default).")
    mode_group.add_argument("--apply", action="store_true", help="Delete matched stale workspace items.")
    parser.add_argument("--keep-artifacts", type=int, default=5, help="Number of newest artifacts/ entries to keep (default: 5).")
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT, help="Repository root path (default: auto-detected).")
    parser.add_argument("--json", action="store_true", help="Output structured JSON summary.")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    if args.keep_artifacts < 0:
        parser.error("--keep-artifacts must be >= 0")

    report = prune_workspace(
        repo_root=args.repo_root,
        keep_artifacts=args.keep_artifacts,
        apply=bool(args.apply),
    )
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        verb = "Pruned" if args.apply else "Would prune"
        mb = report["reclaimable_bytes"] / (1024.0 * 1024.0)
        print(f"=== Workspace Prune ({report['mode']}, keep_artifacts={report['keep_artifacts']}, data/ untouched) ===")
        print(f"  stale artifacts/ : {len(report['stale_artifacts'])}")
        for item in report["stale_artifacts"]:
            print(f"    - {item}")
        print(f"  empty work/ dirs : {len(report['empty_work_dirs'])}")
        for item in report["empty_work_dirs"]:
            print(f"    - {item}")
        print(f"  orphan test .pyc : {len(report['orphan_test_pyc'])}")
        for item in report["orphan_test_pyc"]:
            print(f"    - {item}")
        print(f"  stale swift cache: {len(report['stale_swift_cache'])}")
        for item in report["stale_swift_cache"]:
            print(f"    - {item}")
        print(f"{verb} {report['candidate_count']} item(s) (~{mb:.2f} MB).")
        if not args.apply and report["candidate_count"] > 0:
            print("Pass --apply to execute deletions.")
        if report["errors"]:
            print("Errors:", file=sys.stderr)
            for err in report["errors"]:
                print(f"  - {err}", file=sys.stderr)

    return 1 if report["errors"] else 0


if __name__ == "__main__":
    sys.exit(main())
