from __future__ import annotations

import functools
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import wave
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"
APP_SOURCES = APP_DIR / "Sources"
VIEWS_DIR = APP_SOURCES / "Views"
BUILD_DIR = Path(os.environ.get("IELTS_SWIFT_BUILD_DIR") or (APP_DIR / ".build" / "debug"))
SWIFT_TEST_CACHE_DIR = APP_DIR / ".build" / "pytest-swift-cache"
CLI_BIN = Path(os.environ.get("IELTS_CLI_BIN") or (BUILD_DIR / "ielts-cli"))
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
BRIDGE_JS = APP_SOURCES / "Web" / "KoolearnCaptureBridge.js"
PURIFIER_SWIFT = APP_SOURCES / "Web" / "KoolearnPurifier.swift"
WEBVIEW_SWIFT = APP_SOURCES / "Web" / "KoolearnWebView.swift"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"
BRIDGE_HARNESS_JS = FIXTURES_DIR / "capture_regression" / "bridge_harness.js"
PURIFIER_DOM_HARNESS_JS = FIXTURES_DIR / "purifier_dom_harness.js"

MACOS_ONLY_TEST_FILES: tuple[str, ...] = (
    "test_band_calculator.py",
    "test_capture_canonical_dedup.py",
    "test_capture_hardening.py",
    "test_error_classifier.py",
    "test_review_switcher_hierarchy.py",
    "test_scoring_option_a.py",
    "test_stability_integrity.py",
)
_MACOS_ONLY_TEST_FILE_SET = frozenset(MACOS_ONLY_TEST_FILES)


@pytest.hookimpl(tryfirst=True)
def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    for item in items:
        if item.path.name in _MACOS_ONLY_TEST_FILE_SET:
            item.add_marker(pytest.mark.requires_macos)
        if item.get_closest_marker("requires_macos") is None and item.get_closest_marker("linux_fast") is None:
            item.add_marker(pytest.mark.linux_fast)

def init_db(db_path: Path, *, check: bool = True, timeout: float = 20.0) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check:
        assert res.returncode == 0, f"init_db.py failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return res

def open_conn(db_path: Path, *, row_factory: Any = None) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000;")
    conn.execute("PRAGMA foreign_keys = ON;")
    if row_factory is not None:
        conn.row_factory = row_factory
    return conn

def db_tables(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
        ).fetchall()
    }

def db_indexes(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
        ).fetchall()
    }

def table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    return {row[1] for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}

def assert_study_clips_query_plans(conn: sqlite3.Connection) -> None:
    checks = [
        (
            "SELECT id FROM study_clips WHERE LOWER(TRIM(selected_text)) = ? AND LOWER(TRIM(context_sentence)) = ? "
            "ORDER BY id ASC LIMIT 1;",
            ("ubiquitous", "sensors are ubiquitous today."),
            "idx_clips_norm_text_ctx",
        ),
        (
            "SELECT id FROM study_clips WHERE LOWER(TRIM(selected_text)) = ? AND LOWER(TRIM(context_sentence)) = ?;",
            ("ubiquitous", "sensors are ubiquitous today."),
            "idx_clips_norm_text_ctx",
        ),
        (
            "SELECT id, source_test FROM study_clips WHERE skill = 'writing' AND source_test != '' "
            "AND LOWER(TRIM(selected_text)) = ?;",
            ("cohesive",),
            "idx_clips_writing_norm_text",
        ),
    ]
    for sql, params, expected_index in checks:
        plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql, params).fetchall())
        assert (
            f"SEARCH study_clips USING INDEX {expected_index}" in plan
            or f"SEARCH study_clips USING COVERING INDEX {expected_index}" in plan
        ), f"Expected indexed SEARCH via {expected_index} for {sql}, got: {plan}"
        assert "SCAN study_clips" not in plan, f"Unexpected full-table SCAN for {sql}: {plan}"
        assert "TEMP B-TREE" not in plan.upper(), f"Unexpected TEMP B-TREE for {sql}: {plan}"

def resolve_cli_bin() -> Path:
    env_bin = os.environ.get("IELTS_CLI_BIN")
    if env_bin:
        p = Path(env_bin)
        assert p.is_file(), f"IELTS_CLI_BIN missing: {p}"
        return p
    assert CLI_BIN.is_file(), f"ielts-cli binary missing at {CLI_BIN} (run `swift build --package-path app`)"
    return CLI_BIN

def run_cli_raw(
    args: list[str] | str,
    *,
    payload: Any = None,
    raw_input: str | None = None,
    db_path: Path | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 20.0,
) -> subprocess.CompletedProcess[str]:
    cli = resolve_cli_bin()
    cmd = [str(cli), *([args] if isinstance(args, str) else list(args))]
    env = os.environ.copy()
    if db_path is not None:
        env["IELTS_DB_PATH"] = str(db_path)
    if extra_env:
        env.update(extra_env)
    stdin_text = raw_input if raw_input is not None else (json.dumps(payload, ensure_ascii=False) if payload is not None else None)
    return subprocess.run(
        cmd,
        input=stdin_text,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )

def run_cli_json(
    args: list[str] | str,
    *,
    payload: Any = None,
    raw_input: str | None = None,
    db_path: Path | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 20.0,
) -> Any:
    res = run_cli_raw(args, payload=payload, raw_input=raw_input, db_path=db_path, extra_env=extra_env, timeout=timeout)
    assert res.returncode == 0, f"ielts-cli {args} failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return json.loads(res.stdout)

_SWIFT_CACHE_SCHEMA = "pytest-swift-cache-v3"
_SWIFT_CACHE_MAX_ENTRIES = 128
_SWIFT_LINKER_FLAGS = ("-Xlinker", "-dead_strip", "-Xlinker", "-S")
_SWIFT_CACHE_STATS_LOCK = threading.Lock()
_SWIFT_CACHE_STATS: dict[str, int] = {"hits": 0, "misses": 0}
_FILE_SHA_CACHE: dict[tuple[str, int, int], str] = {}
_FILE_SHA_LOCK = threading.Lock()
_FOUNDATION_IMPORT_RE = re.compile(r"^\s*import\s+Foundation\b", re.MULTILINE)
_PYTEST_BASETEMP_RE = re.compile(
    r'(?:/private)?/(?:var/folders/[^\s"\\\'`]+|tmp)/pytest-of-[^\s"\\\'`/]+/pytest-\d+'
)


def _rewrite_swift_regular_string_literals(source: str, replacer: Any) -> str:
    """Apply `replacer` only to text inside regular Swift string literals ("..." and \"\"\"...\"\"\"),
    skipping comments and raw strings (#"..."#, #\"\"\"...\"\"\"#)."""
    out: list[str] = []
    n = len(source)

    def _skip_block_comment(pos: int) -> int:
        start = pos
        depth = 1
        pos += 2
        while pos < n and depth > 0:
            if source.startswith("/*", pos):
                depth += 1
                pos += 2
            elif source.startswith("*/", pos):
                depth -= 1
                pos += 2
            else:
                pos += 1
        out.append(source[start:pos])
        return pos

    def _skip_raw_string(pos: int, hashes: int) -> int:
        start = pos
        is_multi = source.startswith('"""', pos + hashes)
        delim = ('"""' if is_multi else '"') + ("#" * hashes)
        esc_prefix = "\\" + ("#" * hashes)
        j = pos + hashes + (3 if is_multi else 1)
        while j < n:
            if source.startswith(esc_prefix, j):
                j += len(esc_prefix) + 1
                continue
            if source.startswith(delim, j):
                j += len(delim)
                out.append(source[start:j])
                return j
            j += 1
        out.append(source[start:n])
        return n

    def _scan_interpolation(pos: int) -> int:
        depth = 1
        seg_start = pos
        while pos < n and depth > 0:
            if source.startswith("//", pos):
                out.append(source[seg_start:pos])
                nl = source.find("\n", pos)
                end = n if nl == -1 else nl + 1
                out.append(source[pos:end])
                pos = end
                seg_start = pos
            elif source.startswith("/*", pos):
                out.append(source[seg_start:pos])
                pos = _skip_block_comment(pos)
                seg_start = pos
            elif source[pos] == "#":
                hash_end = pos
                while hash_end < n and source[hash_end] == "#":
                    hash_end += 1
                if hash_end < n and source[hash_end] == '"':
                    out.append(source[seg_start:pos])
                    pos = _skip_raw_string(pos, hash_end - pos)
                    seg_start = pos
                else:
                    pos = hash_end
            elif source[pos] == '"':
                out.append(source[seg_start:pos])
                pos = _rewrite_regular_string(pos)
                seg_start = pos
            elif source[pos] == "(":
                depth += 1
                pos += 1
            elif source[pos] == ")":
                depth -= 1
                pos += 1
            else:
                pos += 1
        out.append(source[seg_start:pos])
        return pos

    def _rewrite_regular_string(pos: int) -> int:
        is_multi = source.startswith('"""', pos)
        delim = '"""' if is_multi else '"'
        dlen = len(delim)
        out.append(delim)
        j = pos + dlen
        seg_start = j
        while j < n:
            if source[j] == "\\":
                if j + 1 < n and source[j + 1] == "(":
                    if j > seg_start:
                        out.append(replacer(source[seg_start:j]))
                    out.append("\\(")
                    j = _scan_interpolation(j + 2)
                    seg_start = j
                    continue
                j = min(n, j + 2)
                continue
            if source.startswith(delim, j):
                if j > seg_start:
                    out.append(replacer(source[seg_start:j]))
                out.append(delim)
                return j + dlen
            j += 1
        if n > seg_start:
            out.append(replacer(source[seg_start:n]))
        return n

    i = 0
    seg_start = 0
    while i < n:
        if source.startswith("//", i):
            out.append(source[seg_start:i])
            nl = source.find("\n", i)
            end = n if nl == -1 else nl + 1
            out.append(source[i:end])
            i = end
            seg_start = i
        elif source.startswith("/*", i):
            out.append(source[seg_start:i])
            i = _skip_block_comment(i)
            seg_start = i
        elif source[i] == "#":
            hash_end = i
            while hash_end < n and source[hash_end] == "#":
                hash_end += 1
            if hash_end < n and source[hash_end] == '"':
                out.append(source[seg_start:i])
                i = _skip_raw_string(i, hash_end - i)
                seg_start = i
            else:
                i = hash_end
        elif source[i] == '"':
            out.append(source[seg_start:i])
            i = _rewrite_regular_string(i)
            seg_start = i
        else:
            i += 1
    if seg_start < n:
        out.append(source[seg_start:n])
    return "".join(out)


def _swift_env_expr(env_key: str) -> str:
    return f'\\(ProcessInfo.processInfo.environment["{env_key}"] ?? "")'


def normalize_swift_source_for_cache(
    source: str,
    tmp_path: Path | None = None,
) -> tuple[str, dict[str, str]]:
    """Replace per-run pytest temporary path prefixes inside regular Swift string literals with
    runtime ProcessInfo environment lookups so cached swiftc binaries hit across pytest runs."""
    if not _FOUNDATION_IMPORT_RE.search(source):
        return source, {}

    injected_env: dict[str, str] = {}
    basetemp_to_key: dict[str, str] = {}

    def _replace_basetemp(segment: str) -> str:
        def _sub(match: re.Match[str]) -> str:
            prefix = match.group(0)
            key = basetemp_to_key.get(prefix)
            if key is None:
                key = "IELTS_PYTEST_BASETEMP" if not basetemp_to_key else f"IELTS_PYTEST_BASETEMP_{len(basetemp_to_key) + 1}"
                basetemp_to_key[prefix] = key
                injected_env[key] = prefix
            return _swift_env_expr(key)

        return _PYTEST_BASETEMP_RE.sub(_sub, segment)

    normalized = _rewrite_swift_regular_string_literals(source, _replace_basetemp)

    # Also handle custom --basetemp paths that do not contain a pytest-of-<user>/pytest-<N> segment.
    if tmp_path is not None:
        raw_variants: list[str] = []
        for candidate in (str(tmp_path.resolve()), str(tmp_path)):
            trimmed = candidate.rstrip("/")
            if trimmed and len(trimmed) > 4 and trimmed not in raw_variants:
                raw_variants.append(trimmed)
            if trimmed.startswith("/private/"):
                unpriv = trimmed[len("/private"):]
                if len(unpriv) > 4 and unpriv not in raw_variants:
                    raw_variants.append(unpriv)
        raw_variants.sort(key=len, reverse=True)
        matched_variants = [v for v in raw_variants if v in normalized]
        if matched_variants:
            tmp_to_key: dict[str, str] = {}
            variant_pattern = re.compile(
                r"(?<![A-Za-z0-9_])(" + "|".join(re.escape(v) for v in matched_variants) + r")(?![A-Za-z0-9_-])"
            )

            def _replace_tmpdir(segment: str) -> str:
                def _sub(match: re.Match[str]) -> str:
                    prefix = match.group(1)
                    key = tmp_to_key.get(prefix)
                    if key is None:
                        key = "IELTS_PYTEST_TMPDIR" if not tmp_to_key else f"IELTS_PYTEST_TMPDIR_{len(tmp_to_key) + 1}"
                        tmp_to_key[prefix] = key
                        injected_env[key] = prefix
                    return _swift_env_expr(key)

                return variant_pattern.sub(_sub, segment)

            normalized = _rewrite_swift_regular_string_literals(normalized, _replace_tmpdir)

    return normalized, injected_env

def _prune_swift_cache(cache_dir: Path, max_entries: int = _SWIFT_CACHE_MAX_ENTRIES) -> None:
    if max_entries <= 0 or not cache_dir.is_dir():
        return
    try:
        entries = [p for p in cache_dir.iterdir() if p.is_file() and not p.name.startswith(".")]
        if len(entries) <= max_entries:
            return
        entries.sort(key=lambda p: p.stat().st_mtime_ns, reverse=True)
        for stale in entries[max_entries:]:
            stale.unlink(missing_ok=True)
    except OSError:
        pass

@functools.lru_cache(maxsize=1)
def _swiftc_version() -> str:
    try:
        res = subprocess.run(["swiftc", "--version"], capture_output=True, text=True, timeout=10.0)
        if res.returncode == 0 and res.stdout.strip():
            return " ".join(res.stdout.strip().splitlines())
    except Exception:
        pass
    return "unknown"

def _cached_file_sha256(path: Path) -> str:
    st = path.stat()
    memo_key = (str(path), st.st_size, st.st_mtime_ns)
    with _FILE_SHA_LOCK:
        hit = _FILE_SHA_CACHE.get(memo_key)
    if hit is not None:
        return hit
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    digest = h.hexdigest()
    with _FILE_SHA_LOCK:
        _FILE_SHA_CACHE[memo_key] = digest
    return digest

_SWIFT_MODULE_TRANSITIVE_DEPS: dict[str, tuple[str, ...]] = {
    "IELTSAppCore": ("IELTSViews", "IELTSWeb", "IELTSData"),
    "IELTSViews": ("IELTSWeb", "IELTSData"),
    "IELTSWeb": ("IELTSData",),
    "IELTSData": (),
}

_SWIFT_MODULE_SOURCE_DIRS: dict[str, str] = {
    "IELTSData": "Sources/Data",
    "IELTSWeb": "Sources/Web",
    "IELTSViews": "Sources/Views",
    "IELTSAppCore": "Sources/App",
}

def find_swift_module_path(mod: str, build_dir: Path = BUILD_DIR) -> Path | None:
    """Locate a compiled SwiftPM module across SwiftBuild and native (llbuild) layouts."""
    for candidate in (
        build_dir / f"{mod}.swiftmodule",
        build_dir / "Modules" / f"{mod}.swiftmodule",
    ):
        if candidate.exists():
            return candidate
    return None

def has_swift_module(mod: str, build_dir: Path = BUILD_DIR) -> bool:
    return find_swift_module_path(mod, build_dir) is not None

def _expand_swift_modules(modules: tuple[str, ...]) -> tuple[str, ...]:
    ordered: list[str] = []
    seen: set[str] = set()

    def _visit(name: str) -> None:
        if name in seen:
            return
        seen.add(name)
        ordered.append(name)
        for dep in _SWIFT_MODULE_TRANSITIVE_DEPS.get(name, ()):
            _visit(dep)

    for mod in modules:
        _visit(mod)
    return tuple(ordered)

def resolve_swift_link_inputs(
    modules: tuple[str, ...],
    build_dir: Path = BUILD_DIR,
) -> tuple[list[str], list[str], list[Path]]:
    """Return (include_flags, link_flags, fingerprint_paths) for either SwiftPM build layout.

    - Swift 6.2+ SwiftBuild layout: `<build_dir>/<Mod>.swiftmodule` + `<build_dir>/lib<Mod>.a`.
    - Swift 6.1 native/llbuild layout: `<build_dir>/Modules/<Mod>.swiftmodule` + `<build_dir>/<Mod>.build/*.o`.
    """
    include_dirs: list[Path] = []
    seen_inc: set[Path] = set()
    fingerprint_paths: list[Path] = []

    def _add_inc(directory: Path) -> None:
        if directory not in seen_inc and directory.is_dir():
            seen_inc.add(directory)
            include_dirs.append(directory)

    _add_inc(build_dir)
    if (build_dir / "Modules").is_dir():
        _add_inc(build_dir / "Modules")

    for mod in modules:
        mod_path = find_swift_module_path(mod, build_dir)
        assert mod_path is not None, (
            f"{mod}.swiftmodule missing in {build_dir} (checked {build_dir / f'{mod}.swiftmodule'} "
            f"and {build_dir / 'Modules' / f'{mod}.swiftmodule'}; run `swift build --package-path app` first)"
        )
        _add_inc(mod_path.parent)
        fingerprint_paths.append(mod_path)

    include_flags: list[str] = []
    for inc in include_dirs:
        include_flags.extend(["-I", str(inc)])

    if all(
        (build_dir / f"lib{mod}.a").is_file() or (build_dir / f"lib{mod}.dylib").is_file()
        for mod in modules
    ):
        link_flags = ["-L", str(build_dir)]
        for mod in modules:
            link_flags.append(f"-l{mod}")
            for lib_name in (f"lib{mod}.a", f"lib{mod}.dylib"):
                lib_path = build_dir / lib_name
                if lib_path.is_file():
                    fingerprint_paths.append(lib_path)
        return include_flags, link_flags, fingerprint_paths

    link_flags = ["-L", str(build_dir)]
    for mod in _expand_swift_modules(modules):
        static_lib = build_dir / f"lib{mod}.a"
        dylib = build_dir / f"lib{mod}.dylib"
        if static_lib.is_file():
            link_flags.append(str(static_lib))
            fingerprint_paths.append(static_lib)
            continue
        if dylib.is_file():
            link_flags.append(str(dylib))
            fingerprint_paths.append(dylib)
            continue
        obj_dir = build_dir / f"{mod}.build"
        objs = sorted(obj_dir.rglob("*.o")) if obj_dir.is_dir() else []
        assert objs, (
            f"Compiled library/objects for {mod} missing in {build_dir} "
            f"(checked lib{mod}.a, lib{mod}.dylib, and {obj_dir}/*.o; run `swift build --package-path app` first)"
        )
        link_flags.extend(str(o) for o in objs)
        fingerprint_paths.extend(objs)

    return include_flags, link_flags, fingerprint_paths

def _iter_build_fingerprint_files(
    modules: tuple[str, ...],
    *,
    app_dir: Path = APP_DIR,
) -> list[tuple[str, Path]]:
    resolved_app = app_dir.resolve()
    found: dict[str, Path] = {}

    def _add_file(path: Path) -> None:
        if path.is_file() and path.name != ".DS_Store":
            found[path.relative_to(resolved_app).as_posix()] = path

    for manifest_name in ("Package.swift", "Package.resolved"):
        _add_file(resolved_app / manifest_name)

    for mod in _expand_swift_modules(modules):
        rel_src_dir = _SWIFT_MODULE_SOURCE_DIRS.get(mod)
        if rel_src_dir is None:
            raise KeyError(f"Unknown Swift module for source fingerprinting: {mod}")
        src_dir = resolved_app / rel_src_dir
        if src_dir.is_dir():
            for child in sorted(src_dir.rglob("*")):
                _add_file(child)

    return [(k, found[k]) for k in sorted(found)]

def get_swift_test_cache_dir() -> Path:
    override = os.environ.get("IELTS_PYTEST_SWIFT_CACHE_DIR", "").strip()
    return Path(override).expanduser().resolve() if override else SWIFT_TEST_CACHE_DIR

def compute_swift_cache_key(
    source: str,
    *,
    modules: tuple[str, ...] = ("IELTSData",),
    frameworks: tuple[str, ...] = (),
    parse_as_library: bool = False,
    build_dir: Path = BUILD_DIR,
    swift_version: str | None = None,
    app_dir: Path = APP_DIR,
    linker_flags: tuple[str, ...] = _SWIFT_LINKER_FLAGS,
) -> str:
    del build_dir  # Kept for signature compatibility; keys are portable across clean build dirs.
    h = hashlib.sha256()
    h.update(_SWIFT_CACHE_SCHEMA.encode("utf-8"))
    h.update(b"\0")
    h.update((swift_version if swift_version is not None else _swiftc_version()).encode("utf-8"))
    h.update(b"\0")
    h.update(json.dumps({
        "modules": list(modules),
        "frameworks": list(frameworks),
        "parse_as_library": bool(parse_as_library),
        "linker_flags": list(linker_flags),
    }, sort_keys=True).encode("utf-8"))
    h.update(b"\0")
    for rel_name, src_file in _iter_build_fingerprint_files(modules, app_dir=app_dir):
        h.update(rel_name.encode("utf-8"))
        h.update(b"=")
        h.update(_cached_file_sha256(src_file).encode("ascii"))
        h.update(b"\0")
    h.update(b"--SOURCE--\0")
    h.update(source.encode("utf-8"))
    return h.hexdigest()[:24]

def _record_swift_cache_outcome(hit: bool) -> None:
    with _SWIFT_CACHE_STATS_LOCK:
        _SWIFT_CACHE_STATS["hits" if hit else "misses"] += 1

def _format_swift_cache_summary(hits: int, misses: int) -> str:
    total = hits + misses
    hit_rate = (hits / total) * 100.0 if total > 0 else 0.0
    return f"pytest-swift-cache: {hits}/{total} hits ({hit_rate:.1f}%), {misses} misses"

def pytest_terminal_summary(terminalreporter: pytest.TerminalReporter) -> None:
    with _SWIFT_CACHE_STATS_LOCK:
        hits = _SWIFT_CACHE_STATS["hits"]
        misses = _SWIFT_CACHE_STATS["misses"]
    if hits + misses > 0:
        terminalreporter.write_line(_format_swift_cache_summary(hits, misses))

def compile_and_run_swift(
    tmp_path: Path,
    name: str,
    source: str,
    *,
    modules: tuple[str, ...] = ("IELTSData",),
    frameworks: tuple[str, ...] = (),
    parse_as_library: bool = False,
    symlink_views_bundle: bool = False,
    run_args: list[str] | None = None,
    stdin_input: str | None = None,
    env: dict[str, str] | None = None,
    compile_timeout: float = 60.0,
    run_timeout: float = 30.0,
    build_dir: Path = BUILD_DIR,
) -> str:
    include_flags, link_flags, _ = resolve_swift_link_inputs(modules, build_dir=build_dir)

    use_cache = os.environ.get("IELTS_PYTEST_SWIFT_CACHE", "1").strip().lower() not in ("0", "false", "no", "off")
    safe_name = re.sub(r"[^A-Za-z0-9_.-]+", "_", name) or "swift_probe"
    compiled_source, cache_env = normalize_swift_source_for_cache(source, tmp_path=tmp_path) if use_cache else (source, {})
    exe_to_run: Path

    if use_cache:
        cache_dir = get_swift_test_cache_dir()
        cache_dir.mkdir(parents=True, exist_ok=True)
        cache_key = compute_swift_cache_key(
            compiled_source,
            modules=modules,
            frameworks=frameworks,
            parse_as_library=parse_as_library,
            build_dir=build_dir,
        )
        cached_exe = cache_dir / f"{safe_name}_{cache_key}"
        if not (cached_exe.is_file() and os.access(cached_exe, os.X_OK)):
            swift_src = tmp_path / f"{name}.swift"
            swift_src.write_text(compiled_source, encoding="utf-8")
            tmp_exe = cache_dir / f".{safe_name}_{cache_key}.{os.getpid()}.{threading.get_ident()}.tmp"
            cmd = ["swiftc"]
            if parse_as_library:
                cmd.append("-parse-as-library")
            cmd.extend(include_flags)
            cmd.extend(link_flags)
            cmd.append("-lsqlite3")
            for fw in frameworks:
                cmd.extend(["-framework", fw])
            cmd.extend(_SWIFT_LINKER_FLAGS)
            cmd.extend([str(swift_src), "-o", str(tmp_exe)])

            comp = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=compile_timeout)
            if comp.returncode != 0:
                tmp_exe.unlink(missing_ok=True)
                assert comp.returncode == 0, f"swiftc failed for {name}:\nstdout={comp.stdout}\nstderr={comp.stderr}"
            os.replace(tmp_exe, cached_exe)
            _prune_swift_cache(cache_dir)
            _record_swift_cache_outcome(hit=False)
        else:
            _record_swift_cache_outcome(hit=True)
            try:
                os.utime(cached_exe, None)
            except OSError:
                pass

        if symlink_views_bundle:
            views_bundle = build_dir / "IELTSWorkbench_IELTSViews.bundle"
            if views_bundle.exists():
                link_target = tmp_path / views_bundle.name
                if not link_target.exists():
                    link_target.symlink_to(views_bundle)
            exe_to_run = tmp_path / name
            exe_to_run.unlink(missing_ok=True)
            try:
                os.link(cached_exe, exe_to_run)
            except OSError:
                shutil.copy2(cached_exe, exe_to_run)
        else:
            exe_to_run = cached_exe
    else:
        swift_src = tmp_path / f"{name}.swift"
        exe_to_run = tmp_path / name
        swift_src.write_text(compiled_source, encoding="utf-8")

        if symlink_views_bundle:
            views_bundle = build_dir / "IELTSWorkbench_IELTSViews.bundle"
            if views_bundle.exists():
                link_target = tmp_path / views_bundle.name
                if not link_target.exists():
                    link_target.symlink_to(views_bundle)

        cmd = ["swiftc"]
        if parse_as_library:
            cmd.append("-parse-as-library")
        cmd.extend(include_flags)
        cmd.extend(link_flags)
        cmd.append("-lsqlite3")
        for fw in frameworks:
            cmd.extend(["-framework", fw])
        cmd.extend(_SWIFT_LINKER_FLAGS)
        cmd.extend([str(swift_src), "-o", str(exe_to_run)])

        comp = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=compile_timeout)
        assert comp.returncode == 0, f"swiftc failed for {name}:\nstdout={comp.stdout}\nstderr={comp.stderr}"

    run_env = os.environ.copy()
    if cache_env:
        run_env.update(cache_env)
    if env:
        run_env.update(env)
    # Prevent Swift harnesses from ever accidentally falling back to live data/ielts.db or data/attachments/.
    isolated_data_dir = tmp_path / "_pytest_isolated_data"
    if not (env and "IELTS_DB_PATH" in env) and not run_env.get("IELTS_DB_PATH"):
        run_env["IELTS_DB_PATH"] = str(isolated_data_dir / "ielts.db")
    if not (env and "IELTS_ATTACHMENTS_DIR" in env) and not run_env.get("IELTS_ATTACHMENTS_DIR"):
        if env and env.get("IELTS_DB_PATH"):
            run_env["IELTS_ATTACHMENTS_DIR"] = str(Path(env["IELTS_DB_PATH"]).expanduser().parent / "attachments")
        else:
            run_env["IELTS_ATTACHMENTS_DIR"] = str(isolated_data_dir / "attachments")
    run = subprocess.run(
        [str(exe_to_run), *(run_args or [])],
        input=stdin_input,
        cwd=str(REPO_ROOT),
        env=run_env,
        capture_output=True,
        text=True,
        timeout=run_timeout,
    )
    assert run.returncode == 0, f"Swift harness {name} failed (rc={run.returncode}):\nstdout={run.stdout}\nstderr={run.stderr}"
    return run.stdout

def run_bridge_harness(payload: dict[str, Any], *, bridge_js: Path = BRIDGE_JS, timeout: float = 25.0) -> dict[str, Any]:
    assert bridge_js.exists(), f"Capture bridge script missing: {bridge_js}"
    node_bin = shutil.which("node")
    assert node_bin is not None, "node executable not found on PATH"
    cfg = dict(payload)
    cfg.setdefault("bridgePath", str(bridge_js))
    res = subprocess.run(
        [node_bin, str(BRIDGE_HARNESS_JS)],
        input=json.dumps(cfg, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert res.returncode == 0, f"bridge_harness.js failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return json.loads(res.stdout)

def create_attachment(db_path: Path, rel_path: str, payload: bytes) -> Path:
    full_path = db_path.parent / "attachments" / rel_path
    full_path.parent.mkdir(parents=True, exist_ok=True)
    full_path.write_bytes(payload)
    return full_path

def write_test_wav(path: Path, duration_sec: float = 0.5, sample_rate: int = 16_000, seed: int = 0) -> Path:
    n_frames = max(160, int(duration_sec * sample_rate))
    frame = bytes([(seed & 0xFF), ((seed >> 8) & 0x7F)])
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(frame * n_frames)
    return path

def line_number_at(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1

def extract_brace_block(code: str, open_brace_idx: int) -> str:
    depth = 0
    for idx in range(open_brace_idx, len(code)):
        ch = code[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return code[open_brace_idx : idx + 1]
    return code[open_brace_idx:]

def extract_method_body(code: str, func_pattern: str) -> str:
    match = re.search(func_pattern, code, re.DOTALL)
    assert match is not None, f"Could not find method matching {func_pattern!r}"
    brace_idx = code.find("{", match.end() - 1)
    assert brace_idx != -1, f"Could not find opening brace for {func_pattern!r}"
    return extract_brace_block(code, brace_idx)

def extract_class_body(code: str, class_name: str) -> str:
    match = re.search(rf"\bclass\s+{re.escape(class_name)}\b[^{{]*\{{", code)
    assert match is not None, f"Could not find class {class_name}"
    return extract_brace_block(code, match.end() - 1)

def strip_css_comments(css: str) -> str:
    return re.sub(r"/\*.*?\*/", "", css, flags=re.DOTALL)
