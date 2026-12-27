from __future__ import annotations

import ast
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import textwrap
import tomllib
from pathlib import Path

from conftest import (
    APP_DIR,
    MACOS_ONLY_TEST_FILES,
    REPO_ROOT,
    SWIFT_TEST_CACHE_DIR,
    _SWIFT_CACHE_MAX_ENTRIES,
    compute_swift_cache_key,
    db_indexes,
    db_tables,
    init_db,
    normalize_swift_source_for_cache,
    open_conn,
)
from test_design_system_lint import strip_swift_comments_and_strings

BUILD_APP_SH = APP_DIR / "scripts" / "build_app.sh"
CI_WORKFLOW_YML = REPO_ROOT / ".github" / "workflows" / "ci.yml"
SETUP_CODESIGN_SH = APP_DIR / "scripts" / "setup_local_codesign.sh"
ENTITLEMENTS_PLIST = APP_DIR / "scripts" / "IELTSWorkbench.entitlements"
PRUNE_SCRIPT = REPO_ROOT / "scripts" / "prune_workspace.py"
COMMON_SCRIPT = REPO_ROOT / "scripts" / "_common.py"
CAPTURE_SCRIPT = REPO_ROOT / "scripts" / "capture_ui_screenshots.py"
BENCH_SCRIPT = REPO_ROOT / "scripts" / "benchmark_perf.py"

BUILD_AND_VERIFY_DOC = REPO_ROOT / "docs" / "runbooks" / "build-and-verify.md"
AGENTS_DOC = REPO_ROOT / "AGENTS.md"
README_DOC = REPO_ROOT / "README.md"
PYPROJECT_TOML = REPO_ROOT / "pyproject.toml"
UV_LOCK = REPO_ROOT / "uv.lock"
AGY_WORKFLOW_DOC = REPO_ROOT / "docs" / "runbooks" / "agy-workflow.md"
UI_DESIGN_SYSTEM_DOC = REPO_ROOT / "docs" / "standards" / "ui-design-system.md"
ADR_0002_DOC = REPO_ROOT / "docs" / "adr" / "0002-dual-layer-passive-js-capture-snapshot-fallback.md"
ADR_0003_DOC = REPO_ROOT / "docs" / "adr" / "0003-black-box-core-cli-verification.md"
ADR_TEMPLATE_DOC = REPO_ROOT / "docs" / "adr" / "TEMPLATE.md"
REF_DIR = REPO_ROOT / "docs" / "reference"
REF_INDEX_DOC = REF_DIR / "INDEX.md"


def _probe_live_schema_metrics(tmp_path: Path) -> tuple[str, int, int, int]:
    db_path = tmp_path / "hygiene_schema_probe.db"
    init_db(db_path, timeout=15.0)
    with open_conn(db_path) as conn:
        user_ver = int(conn.execute("PRAGMA user_version;").fetchone()[0])
        schema_ver = str(conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone()[0])
        tables = db_tables(conn) - {"sqlite_sequence"}
        explicit_indexes = {
            row[0]
            for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='index' AND sql IS NOT NULL AND name NOT LIKE 'sqlite_%';"
            ).fetchall()
        }
        assert explicit_indexes.issubset(db_indexes(conn))
    return schema_ver, user_ver, len(tables), len(explicit_indexes)


class TestSchemaAndDocsAlignment:
    def test_build_and_verify_doc_matches_init_db_schema_version_and_index_count(self, tmp_path: Path) -> None:
        text = BUILD_AND_VERIFY_DOC.read_text(encoding="utf-8")
        schema_ver, user_ver, table_count, index_count = _probe_live_schema_metrics(tmp_path)

        assert f"Schema v{schema_ver}" in text
        assert f"user_version = {user_ver}" in text
        assert f"{table_count} 张表" in text
        assert f"{index_count} 条显式索引" in text

        # Ensure stale v12.0 / v13.0 version & index-count assertions have been eliminated
        assert "Schema v12.0" not in text
        assert "user_version = 1200" not in text
        assert "37 条显式索引" not in text
        assert "user_version = 1300" not in text
        assert "44 条显式索引" not in text

        # New Wave 1/Wave 2 verification & ops commands documented
        for required_token in (
            "swift test --package-path app",
            "ielts-cli db-backup",
            "ielts-cli db-verify-backup",
            "ielts-cli agy-lint",
            "setup_local_codesign.sh",
            "IELTSWorkbench.entitlements",
            "prune_workspace.py",
        ):
            assert required_token in text, f"Missing {required_token!r} in build-and-verify.md"

    def test_agy_workflow_doc_aligned_to_v14_and_documents_agy_lint(self, tmp_path: Path) -> None:
        text = AGY_WORKFLOW_DOC.read_text(encoding="utf-8")
        schema_ver, user_ver, _, _ = _probe_live_schema_metrics(tmp_path)
        assert f"Schema v{schema_ver}" in text
        assert f"user_version = {user_ver}" in text
        assert "Schema v12.0" not in text
        assert "user_version = 1300" not in text
        assert "ielts-cli agy-lint" in text
        assert "ielts-cli db-backup" in text
        assert "ielts-cli db-verify-backup" in text
        assert "ielts-cli obs-inputs" in text
        assert "ielts-cli obs-audio-events" in text
        assert "ielts-cli speaking-takes" in text

    def test_docs_standards_slot_reference_hygiene_and_adr_0003_amended(self) -> None:
        assert UI_DESIGN_SYSTEM_DOC.is_file(), "UI design system standard must live under docs/standards/"
        assert ADR_TEMPLATE_DOC.is_file(), "docs/adr/TEMPLATE.md must be present"

        # Legacy supplement / observability reference docs must stay removed
        ref_files = sorted(p.name for p in REF_DIR.iterdir() if p.is_file())
        assert ref_files == ["INDEX.md"], f"Expected only INDEX.md in docs/reference/, found: {ref_files}"
        assert not list((REPO_ROOT / "docs").rglob("*-supplement.md"))

        index_text = REF_INDEX_DOC.read_text(encoding="utf-8")
        assert "| :--- | :--- | :--- |" in index_text
        for removed_name in (
            "ui-design-system.md",
            "observability-spec.md",
            "observability-stage2-supplement.md",
            "schema-v12-observability-supplement.md",
            "schema-v13-canonical-identity-supplement.md",
            "schema-v14-observability-supplement.md",
        ):
            assert removed_name not in index_text, f"Stale reference {removed_name!r} remained in docs/reference/INDEX.md"

        harness_cfg = json.loads((REPO_ROOT / ".agents" / "harness.json").read_text(encoding="utf-8"))
        allowlist = (harness_cfg.get("docs") or {}).get("allowlist") or {}
        assert allowlist == {
            "standards": ["ui-design-system.md"],
            "runbooks": ["agy-workflow.md", "build-and-verify.md"],
            "reference": [],
        }

        adr3_text = ADR_0003_DOC.read_text(encoding="utf-8")
        assert "IELTSAppCore" in adr3_text
        assert ".testTarget" in adr3_text
        assert "app/Tests/" in adr3_text
        assert "swift test --package-path app" in adr3_text

        # User explicitly rejected revising ADR-0002; ensure it remains untouched
        assert ADR_0002_DOC.is_file()
        adr2_text = ADR_0002_DOC.read_text(encoding="utf-8")
        assert "Amendment" not in adr2_text and "演进修订" not in adr2_text

    def test_python_toolchain_pinned_and_active_docs_use_frozen_uv_pytest(self) -> None:
        assert PYPROJECT_TOML.is_file(), "Missing root pyproject.toml"
        assert UV_LOCK.is_file(), "Missing root uv.lock"

        pyproject = tomllib.loads(PYPROJECT_TOML.read_text(encoding="utf-8"))
        project = pyproject.get("project") or {}
        assert project.get("requires-python") == ">=3.11"

        dev_deps = (pyproject.get("dependency-groups") or {}).get("dev") or []
        assert any(dep.startswith("pytest") for dep in dev_deps), "pyproject.toml must pin pytest in [dependency-groups].dev"

        uv_cfg = (pyproject.get("tool") or {}).get("uv") or {}
        assert uv_cfg.get("package") is False, "pyproject.toml must set [tool.uv] package = false"

        pytest_cfg = ((pyproject.get("tool") or {}).get("pytest") or {}).get("ini_options") or {}
        assert pytest_cfg.get("testpaths") == ["tests"]
        assert pytest_cfg.get("pythonpath") == ["tests"]

        for doc_path in (AGENTS_DOC, README_DOC, BUILD_AND_VERIFY_DOC):
            text = doc_path.read_text(encoding="utf-8")
            rel = doc_path.relative_to(REPO_ROOT)
            assert "uv run --frozen pytest" in text, f"Missing 'uv run --frozen pytest' in {rel}"
            assert "--with pytest" not in text, f"Unpinned '--with pytest' must not appear in active doc {rel}"

    def test_top_level_docs_and_runbook_document_swift_test_command_when_test_target_exists(self) -> None:
        pkg_text = strip_swift_comments_and_strings((APP_DIR / "Package.swift").read_text(encoding="utf-8"))
        assert re.search(r"\.testTarget\s*\(", pkg_text) is not None, (
            "Expected .testTarget declaration in app/Package.swift"
        )

        swift_test_cmd = "swift test --package-path app -Xswiftc -warnings-as-errors"
        harness_swift_test_cmd = "harness watch --timeout 3m -- swift test --package-path app -Xswiftc -warnings-as-errors"

        agents_text = AGENTS_DOC.read_text(encoding="utf-8")
        assert harness_swift_test_cmd in agents_text, (
            f"Missing {harness_swift_test_cmd!r} in AGENTS.md"
        )

        readme_text = README_DOC.read_text(encoding="utf-8")
        assert swift_test_cmd in readme_text, (
            f"Missing {swift_test_cmd!r} in README.md"
        )

        runbook_text = BUILD_AND_VERIFY_DOC.read_text(encoding="utf-8")
        assert any(line.strip() == swift_test_cmd for line in runbook_text.splitlines()), (
            f"Missing standalone {swift_test_cmd!r} in docs/runbooks/build-and-verify.md"
        )
        assert harness_swift_test_cmd in runbook_text, (
            f"Missing {harness_swift_test_cmd!r} in docs/runbooks/build-and-verify.md"
        )

    def test_ci_workflow_consolidates_macos_job_and_runs_linux_fast_checks(self, tmp_path: Path) -> None:
        pyproject = tomllib.loads(PYPROJECT_TOML.read_text(encoding="utf-8"))
        pytest_cfg = ((pyproject.get("tool") or {}).get("pytest") or {}).get("ini_options") or {}
        markers = pytest_cfg.get("markers") or []
        assert any(str(m).startswith("linux_fast:") for m in markers), (
            "pyproject.toml must register the linux_fast pytest marker"
        )
        assert any(str(m).startswith("requires_macos:") for m in markers), (
            "pyproject.toml must register the requires_macos pytest marker"
        )
        for filename in MACOS_ONLY_TEST_FILES:
            assert (REPO_ROOT / "tests" / filename).is_file(), (
                f"Missing requires_macos test target: tests/{filename}"
            )

        legacy_task_sleep = "Task.sleep(" + "nanoseconds:"
        agents_text = AGENTS_DOC.read_text(encoding="utf-8")
        assert "uv run --frozen pytest -m linux_fast -v" in agents_text
        assert 'uv run --frozen pytest -m "not linux_fast" -v' in agents_text
        assert legacy_task_sleep in agents_text
        assert "requires_macos" in agents_text

        ci_path = REPO_ROOT / ".github" / "workflows" / "ci.yml"
        ci_text = ci_path.read_text(encoding="utf-8")
        assert "paths-ignore" not in ci_text
        assert "\n  package-app:" not in ci_text
        assert "\n  linux-fast-checks:" in ci_text
        assert "\n  build-and-test:" in ci_text
        assert ci_text.count("runs-on: macos-15") == 1
        assert "macos_required" in ci_text
        assert "timeout-minutes: 45" in ci_text
        assert "fetch-depth: 0" in ci_text
        assert 'CODESIGN_IDENTITY: "-"' in ci_text
        assert "uv run --frozen pytest -m linux_fast -v" in ci_text

        changes_job = ci_text[ci_text.index("\n  changes:"):ci_text.index("\n  linux-fast-checks:")]
        linux_fast_job = ci_text[ci_text.index("\n  linux-fast-checks:"):ci_text.index("\n  build-and-test:")]
        build_job = ci_text[ci_text.index("\n  build-and-test:"):]
        assert 'uv run --frozen pytest -m "not linux_fast" -v' in build_job, (
            'build-and-test must run only the non-linux_fast partition via -m "not linux_fast"'
        )
        assert "uv run --frozen pytest tests/ -v" not in build_job, (
            "build-and-test must not duplicate linux_fast tests via unfiltered pytest tests/ -v"
        )
        assert (
            f'grep -rnF --exclude-dir=__pycache__ "{legacy_task_sleep}" app/Sources app/Tests tests'
            in linux_fast_job
        ), (
            f"linux-fast-checks must run the legacy {legacy_task_sleep}) grep check"
        )
        assert legacy_task_sleep not in build_job, (
            f"build-and-test must not duplicate the legacy {legacy_task_sleep}) check"
        )

        uses_refs = re.findall(r"^\s*uses:\s*([^\s#]+)", ci_text, flags=re.MULTILINE)
        assert uses_refs, "Expected pinned GitHub Actions uses: references in ci.yml"
        for ref in uses_refs:
            assert re.fullmatch(r"[^@\s]+@[0-9a-f]{40}", ref), (
                f"GitHub Action must be pinned to a 40-char commit SHA: {ref!r}"
            )

        # Verify the actual `changes` job filter script across safe and macOS-requiring PR diffs
        run_marker = "        run: |\n"
        assert run_marker in changes_job
        filter_script = textwrap.dedent(changes_job.split(run_marker, 1)[1])

        repo_dir = tmp_path / "filter_repo"
        repo_dir.mkdir()

        def _git(*args: str) -> str:
            res = subprocess.run(
                ["git", *args],
                cwd=str(repo_dir),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert res.returncode == 0, f"git {args} failed:\nstdout={res.stdout}\nstderr={res.stderr}"
            return res.stdout.strip()

        _git("init", "-b", "main")
        _git("config", "user.name", "CI Filter Test")
        _git("config", "user.email", "ci-filter-test@example.com")

        base_files = {
            "README.md": "# base\n",
            ".gitignore": ".venv/\n",
            ".agents/harness.json": "{}\n",
            "docs/note.md": "base doc\n",
            "pyproject.toml": "[project]\nname='x'\n",
            ".github/workflows/ci.yml": "name: CI\n",
            "app/Sources/Foo.swift": "struct Foo {}\n",
            "scripts/init_db.py": "print('ok')\n",
            "tests/conftest.py": (
                "MACOS_ONLY_TEST_FILES = (\n"
                '    "test_band_calculator.py",\n'
                ")\n"
            ),
            "tests/test_auto_capture.py": "def test_ok():\n    assert True\n",
            "tests/test_band_calculator.py": "def test_band():\n    assert True\n",
            "tests/test_perf_benchmark_harness.py": (
                "import pytest\n"
                "@pytest.mark.requires_macos\n"
                "def test_cli():\n"
                "    assert True\n"
            ),
        }
        for rel, content in base_files.items():
            p = repo_dir / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        _git("add", "-A")
        _git("commit", "-m", "base")
        base_sha = _git("rev-parse", "HEAD")

        def _run_filter(
            *,
            event_name: str = "pull_request",
            updates: dict[str, str | None] | None = None,
        ) -> dict[str, str]:
            _git("checkout", "-f", base_sha)
            _git("clean", "-fd")
            if updates:
                for rel, content in updates.items():
                    target = repo_dir / rel
                    if content is None:
                        target.unlink()
                    else:
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_text(content, encoding="utf-8")
                _git("add", "-A")
                _git("commit", "-m", "pr change")
            out_file = tmp_path / "github_output.txt"
            out_file.write_text("", encoding="utf-8")
            env = dict(os.environ)
            env.update(
                {
                    "EVENT_NAME": event_name,
                    "BASE_SHA": base_sha,
                    "GITHUB_OUTPUT": str(out_file),
                }
            )
            res = subprocess.run(
                ["bash", "-c", filter_script],
                cwd=str(repo_dir),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert res.returncode == 0, f"CI filter script failed:\nstdout={res.stdout}\nstderr={res.stderr}"
            parsed: dict[str, str] = {}
            for line in out_file.read_text(encoding="utf-8").splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    parsed[k.strip()] = v.strip()
            return parsed

        # Safe PR categories -> macos_required=false
        for label, updates in (
            ("docs only", {"docs/note.md": "updated doc\n", "README.md": "# updated\n"}),
            ("gitignore only", {".gitignore": ".venv/\n.pytest_cache/\n"}),
            ("agents config only", {".agents/harness.json": '{"ok": true}\n'}),
            ("pure linux_fast test only", {"tests/test_auto_capture.py": "def test_ok():\n    assert 1 == 1\n"}),
            (
                "combined safe categories",
                {
                    "docs/note.md": "doc2\n",
                    ".gitignore": ".venv/\n*.pyc\n",
                    ".agents/harness.json": '{"v": 2}\n',
                    "tests/test_auto_capture.py": "def test_ok():\n    assert 2 == 2\n",
                },
            ),
        ):
            outputs = _run_filter(updates=updates)
            assert outputs["macos_required"] == "false", f"{label} unexpectedly required macOS: {outputs}"
            assert outputs["app_changed"] == "false", f"{label} unexpectedly set app_changed=true: {outputs}"

        # Non-exempt, macOS-tagged, deleted, or marker-stripped paths -> macos_required=true
        for label, updates, expected_app_changed in (
            ("app swift change", {"app/Sources/Foo.swift": "struct Foo { let x = 1 }\n"}, "true"),
            ("ci workflow change", {".github/workflows/ci.yml": "name: CI v2\n"}, "true"),
            ("tests/conftest.py change", {"tests/conftest.py": base_files["tests/conftest.py"] + "# edit\n"}, "false"),
            (
                "requires_macos test file edit",
                {"tests/test_perf_benchmark_harness.py": base_files["tests/test_perf_benchmark_harness.py"] + "# edit\n"},
                "false",
            ),
            (
                "removing requires_macos marker from base test",
                {"tests/test_perf_benchmark_harness.py": "def test_cli():\n    assert True\n"},
                "false",
            ),
            ("MACOS_ONLY_TEST_FILES edit", {"tests/test_band_calculator.py": "def test_band():\n    assert 1 == 1\n"}, "false"),
            ("pyproject.toml edit", {"pyproject.toml": "[project]\nname='y'\n"}, "false"),
            ("scripts edit", {"scripts/init_db.py": "print('v2')\n"}, "false"),
            ("deleted test file", {"tests/test_auto_capture.py": None}, "false"),
        ):
            outputs = _run_filter(updates=updates)
            assert outputs["macos_required"] == "true", f"{label} must require macOS: {outputs}"
            assert outputs["app_changed"] == expected_app_changed, f"{label} app_changed mismatch: {outputs}"

        # Non-PR events always default to app_changed=true and macos_required=true
        for event_name in ("push", "workflow_dispatch"):
            outputs = _run_filter(event_name=event_name)
            assert outputs == {"app_changed": "true", "macos_required": "true"}


class TestBuildAndCodesignHygiene:
    def test_build_app_script_enforces_warnings_as_errors_and_codesign_identity(self) -> None:
        text = BUILD_APP_SH.read_text(encoding="utf-8")
        assert "-warnings-as-errors" in text
        assert "CODESIGN_IDENTITY" in text
        assert "IELTSWorkbench Local Dev" in text
        assert "IELTSWorkbench.entitlements" in text
        assert "setup_local_codesign.sh" in text
        assert "security find-identity -v -p codesigning" in text
        assert "NSAllowsArbitraryLoadsInWebContent" in text
        assert "--disable-index-store" in text
        assert re.search(r'\[\[ "\$CONFIG" == "release" \|\| "\$\{CI:-\}" == "true" \]\]', text)
        assert "-Xswiftc -g" in text
        assert "dsymutil" in text

        codesign_args_blocks = re.findall(r"^\s*CODESIGN_ARGS\+?=\(([^)]*)\)", text, flags=re.MULTILINE)
        assert codesign_args_blocks, "Expected CODESIGN_ARGS definition in app/scripts/build_app.sh"
        assert all("--deep" not in block for block in codesign_args_blocks), (
            "CODESIGN_ARGS must not include deprecated --deep flag for signing"
        )
        codesign_sign_lines = [line for line in text.splitlines() if re.search(r"\bcodesign\b.*--sign\b", line)]
        assert codesign_sign_lines, "Expected codesign --sign invocation in app/scripts/build_app.sh"
        assert all("--deep" not in line for line in codesign_sign_lines), (
            "codesign --sign invocation must not pass deprecated --deep flag"
        )
        assert "codesign --verify --deep --strict" in text

        res = subprocess.run(["bash", "-n", str(BUILD_APP_SH)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert res.returncode == 0, f"bash -n build_app.sh failed:\n{res.stderr}"

    def test_ci_workflow_splits_swift_caches_versions_by_toolchain_and_disables_index_store(self) -> None:
        text = CI_WORKFLOW_YML.read_text(encoding="utf-8")
        pinned_sha = "55cc8345863c7cc4c66a329aec7e433d2d1c52a9"

        # Must use split restore/save with the pinned SHA in the consolidated build-and-test job, never unsplit actions/cache@
        assert "actions/cache@" not in text
        assert text.count(f"uses: actions/cache/restore@{pinned_sha}") == 1
        assert text.count(f"uses: actions/cache/save@{pinned_sha}") == 1

        build_job = text[text.index("  build-and-test:"):]

        assert "shasum -a 256" in build_job, "build-and-test must hash swift --version with shasum -a 256"
        assert "swift_version_hash=" in build_job, "build-and-test must export swift_version_hash"
        assert build_job.index("swift_version_hash=") < build_job.index(f"actions/cache/restore@{pinned_sha}"), (
            "build-and-test must compute swift_version_hash before cache restore"
        )

        expected_prefix = (
            "pytest-swift-cache-v1-${{ runner.os }}-${{ runner.arch }}-"
            "${{ steps.swift-version.outputs.swift_version_hash }}-"
        )
        assert build_job.count("path: app/.build/pytest-swift-cache") == 2, (
            "build-and-test must restore and save only app/.build/pytest-swift-cache"
        )
        assert "path: app/.build\n" not in build_job, (
            "build-and-test must not cache all of app/.build"
        )
        assert f"key: {expected_prefix}" in build_job, f"build-and-test primary cache key missing {expected_prefix}"
        assert f"restore-keys: |\n            {expected_prefix}" in build_job, (
            f"build-and-test restore-keys missing {expected_prefix}"
        )
        assert "github.event_name == 'push' && github.ref == 'refs/heads/main'" in build_job, (
            "build-and-test must guard cache save to push on main"
        )
        assert "cache-hit != 'true'" in build_job, "build-and-test must skip cache save on exact cache hit"
        assert "steps.cache-pytest-swift.outputs.cache-primary-key" in build_job, (
            "build-and-test must save using cache-primary-key from restore step"
        )
        assert "*/index/store" not in build_job, (
            "build-and-test does not need index/store pruning when only pytest-swift-cache is saved"
        )

        # build-and-test must hash only app/Package.swift and app/Sources/**, disable index store, and prune before save
        build_key_match = re.search(r"key:\s*(pytest-swift-cache-v1-.+)", build_job)
        assert build_key_match is not None
        assert "'app/Package.swift'" in build_key_match.group(1)
        assert "'app/Sources/**'" in build_key_match.group(1)
        assert "tests/**" not in build_key_match.group(1)
        assert "'app/Tests/**'" not in build_key_match.group(1)
        assert "'app/scripts/build_app.sh'" not in build_key_match.group(1)

        assert "swift build --package-path app --disable-index-store -Xswiftc -warnings-as-errors" in build_job
        assert "swift test --package-path app --disable-index-store -Xswiftc -warnings-as-errors" in build_job
        assert "pytest-swift-cache.marker" in build_job
        assert build_job.index("pytest-swift-cache.marker") < build_job.index('uv run --frozen pytest -m "not linux_fast" -v')
        assert "find app/.build/pytest-swift-cache" in build_job
        assert "! -newer" in build_job
        assert (
            build_job.index('uv run --frozen pytest -m "not linux_fast" -v')
            < build_job.index("find app/.build/pytest-swift-cache")
            < build_job.index(f"actions/cache/save@{pinned_sha}")
        ), "build-and-test must prune stale pytest Swift probe binaries after pytest and before saving cache"

    def test_entitlements_and_setup_local_codesign_script_valid(self) -> None:
        assert ENTITLEMENTS_PLIST.is_file()
        parsed = plistlib.loads(ENTITLEMENTS_PLIST.read_bytes())
        assert parsed.get("com.apple.security.device.audio-input") is True
        assert parsed.get("com.apple.security.app-sandbox") is not True

        assert SETUP_CODESIGN_SH.is_file()
        assert os.access(SETUP_CODESIGN_SH, os.X_OK)
        setup_text = SETUP_CODESIGN_SH.read_text(encoding="utf-8")
        assert "IELTSWorkbench Local Dev" in setup_text
        assert "extendedKeyUsage" in setup_text and "codeSigning" in setup_text
        assert "keyUsage" in setup_text and "digitalSignature" in setup_text
        assert "-T /usr/bin/codesign" in setup_text
        assert '-passout "pass:' not in setup_text
        assert '-P "$P12_PASS"' not in setup_text
        assert '-k "$KC_PASS"' not in setup_text
        assert '-passout "file:' in setup_text
        assert "security -i" in setup_text

        res = subprocess.run(["bash", "-n", str(SETUP_CODESIGN_SH)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert res.returncode == 0, f"bash -n setup_local_codesign.sh failed:\n{res.stderr}"


class TestSharedPlumbingAndWorkspacePruner:
    def test_shared_env_keys_and_window_probe_deduplicated_across_scripts(self) -> None:
        common_tree = ast.parse(COMMON_SCRIPT.read_text(encoding="utf-8"), filename=str(COMMON_SCRIPT))
        common_assigns: dict[str, ast.AST] = {}
        for node in common_tree.body:
            if isinstance(node, ast.Assign):
                for tgt in node.targets:
                    if isinstance(tgt, ast.Name):
                        common_assigns[tgt.id] = node.value
            elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.value is not None:
                common_assigns[node.target.id] = node.value

        stale_keys_val = ast.literal_eval(common_assigns["STALE_APP_ENV_KEYS"])
        assert "IELTS_DASHBOARD_SKILL" in stale_keys_val
        assert "WINDOW_PROBE_SWIFT" in common_assigns

        for script_path in (CAPTURE_SCRIPT, BENCH_SCRIPT):
            tree = ast.parse(script_path.read_text(encoding="utf-8"), filename=str(script_path))
            imported_from_common: set[str] = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.ImportFrom) and node.module == "_common":
                    imported_from_common.update(alias.name for alias in node.names)
            assert "strip_stale_app_env" in imported_from_common, f"{script_path.name} must import strip_stale_app_env from _common"
            assert imported_from_common & {"compile_window_probe", "write_window_probe_script"}, (
                f"{script_path.name} must import a shared window probe helper from _common"
            )
            src = script_path.read_text(encoding="utf-8")
            assert "IELTS_DASHBOARD_SKILL" not in src, f"{script_path.name} must not duplicate stale env key literals"

    def test_prune_workspace_dry_run_apply_and_strict_data_protection(self, tmp_path: Path) -> None:
        ws = tmp_path / "workspace"
        (ws / "artifacts").mkdir(parents=True)
        (ws / "work").mkdir(parents=True)
        (ws / "tests" / "__pycache__").mkdir(parents=True)
        (ws / "data" / "attachments").mkdir(parents=True)
        (ws / "data" / "backups").mkdir(parents=True)

        # Protected data/ files that MUST NEVER be touched
        db_file = ws / "data" / "ielts.db"
        db_file.write_bytes(b"SQLite live db payload")
        att_file = ws / "data" / "attachments" / "rec.m4a"
        att_file.write_bytes(b"audio bytes")
        bak_file = ws / "data" / "backups" / "snap.db"
        bak_file.write_bytes(b"backup bytes")
        (ws / "data" / ".gitkeep").write_text("", encoding="utf-8")
        data_hashes_before = {
            p.relative_to(ws): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in (db_file, att_file, bak_file)
        }

        # 8 artifact run directories with ascending mtimes (keep newest 5 -> prune 3 oldest)
        (ws / "artifacts" / ".gitkeep").write_text("", encoding="utf-8")
        for idx in range(8):
            run_dir = ws / "artifacts" / f"2026120{idx}-run"
            run_dir.mkdir()
            (run_dir / "report.json").write_text(f'{{"run":{idx}}}', encoding="utf-8")
            ts = 1_700_000_000 + idx * 100
            os.utime(run_dir, (ts, ts))

        # Empty nested work dirs + 1 non-empty work dir
        empty_nested = ws / "work" / "empty_parent" / "empty_child"
        empty_nested.mkdir(parents=True)
        non_empty_work = ws / "work" / "active_task"
        non_empty_work.mkdir()
        (non_empty_work / "keep.txt").write_text("active", encoding="utf-8")

        # Active test pyc + 2 orphan pyc files
        (ws / "tests" / "test_live.py").write_text("def test_ok(): assert True\n", encoding="utf-8")
        live_pyc = ws / "tests" / "__pycache__" / "test_live.cpython-312.pyc"
        live_pyc.write_bytes(b"pyc-live")
        orphan_1 = ws / "tests" / "__pycache__" / "test_removed_old.cpython-312.pyc"
        orphan_2 = ws / "tests" / "__pycache__" / "test_deleted_v2.cpython-312-pytest-8.0.pyc"
        orphan_1.write_bytes(b"pyc-orphan-1")
        orphan_2.write_bytes(b"pyc-orphan-2")

        # 1) Default dry-run leaves everything intact
        dry = subprocess.run(
            [sys.executable, str(PRUNE_SCRIPT), "--repo-root", str(ws), "--keep-artifacts", "5", "--json"],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15,
        )
        assert dry.returncode == 0, dry.stderr
        dry_data = json.loads(dry.stdout)
        assert dry_data["mode"] == "dry_run"
        assert dry_data["data_protected"] is True
        assert len(dry_data["stale_artifacts"]) == 3
        assert len(dry_data["empty_work_dirs"]) == 2
        assert len(dry_data["orphan_test_pyc"]) == 2
        assert dry_data["deleted"] == []
        assert (ws / "artifacts" / "20261200-run").is_dir()
        assert orphan_1.is_file()

        # 2) --apply removes only expected stale/empty/orphan items and preserves data/
        applied = subprocess.run(
            [sys.executable, str(PRUNE_SCRIPT), "--repo-root", str(ws), "--keep-artifacts", "5", "--apply", "--json"],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15,
        )
        assert applied.returncode == 0, applied.stderr
        app_data = json.loads(applied.stdout)
        assert app_data["mode"] == "apply"
        assert app_data["errors"] == []
        assert len(app_data["deleted"]) == 7

        # Oldest 3 artifacts pruned; newest 5 + .gitkeep preserved
        for idx in range(3):
            assert not (ws / "artifacts" / f"2026120{idx}-run").exists()
        for idx in range(3, 8):
            assert (ws / "artifacts" / f"2026120{idx}-run").is_dir()
        assert (ws / "artifacts" / ".gitkeep").is_file()

        # Empty work dirs pruned; non-empty work dir preserved
        assert not (ws / "work" / "empty_parent").exists()
        assert (non_empty_work / "keep.txt").is_file()

        # Orphan pyc pruned; active pyc preserved
        assert not orphan_1.exists() and not orphan_2.exists()
        assert live_pyc.is_file()

        # Protected data/ files and .gitkeep remain untouched even with --keep-artifacts 0
        zero_keep = subprocess.run(
            [sys.executable, str(PRUNE_SCRIPT), "--repo-root", str(ws), "--keep-artifacts", "0", "--apply", "--json"],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15,
        )
        assert zero_keep.returncode == 0, zero_keep.stderr
        zero_data = json.loads(zero_keep.stdout)
        assert zero_data["data_protected"] is True
        assert zero_data["errors"] == []
        assert (ws / "artifacts" / ".gitkeep").is_file()
        assert (ws / "data" / ".gitkeep").is_file()
        for rel, before_sha in data_hashes_before.items():
            assert hashlib.sha256((ws / rel).read_bytes()).hexdigest() == before_sha

    def test_path_size_bytes_behavior_and_shared_import_hygiene(self, tmp_path: Path) -> None:
        # 1) Missing path, single file, nested directories, nested file symlinks, and root symlinks
        missing = tmp_path / "does_not_exist"

        single_file = tmp_path / "single.bin"
        single_file.write_bytes(b"1234567")

        nested_dir = tmp_path / "tree"
        (nested_dir / "sub" / "deep").mkdir(parents=True)
        (nested_dir / "a.bin").write_bytes(b"abcd")
        (nested_dir / "sub" / "b.bin").write_bytes(b"12345")
        (nested_dir / "sub" / "deep" / "c.bin").write_bytes(b"xyz")
        external_target = tmp_path / "external.bin"
        external_target.write_bytes(b"0" * 100)
        (nested_dir / "sub" / "link_to_external.bin").symlink_to(external_target)

        root_file_link = tmp_path / "root_file_link"
        root_file_link.symlink_to(single_file)

        root_dir_link = tmp_path / "root_dir_link"
        root_dir_link.symlink_to(nested_dir)

        broken_link = tmp_path / "broken_link"
        broken_link.symlink_to(tmp_path / "nonexistent_target")

        probe = (
            "import json, sys\n"
            "from pathlib import Path\n"
            "from _common import path_size_bytes\n"
            "paths = [Path(p) for p in sys.argv[1:]]\n"
            "out = [\n"
            "    [path_size_bytes(p), path_size_bytes(p, skip_root_symlink=False), path_size_bytes(p, skip_root_symlink=True)]\n"
            "    for p in paths\n"
            "]\n"
            "print(json.dumps(out))\n"
        )
        env = dict(os.environ)
        scripts_dir = str(REPO_ROOT / "scripts")
        env["PYTHONPATH"] = f"{scripts_dir}{os.pathsep}{env['PYTHONPATH']}" if env.get("PYTHONPATH") else scripts_dir
        res = subprocess.run(
            [
                sys.executable,
                "-c",
                probe,
                str(missing),
                str(single_file),
                str(nested_dir),
                str(root_file_link),
                str(root_dir_link),
                str(broken_link),
            ],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=15,
        )
        assert res.returncode == 0, res.stderr
        results = json.loads(res.stdout)
        assert results == [
            [0, 0, 0],       # missing path
            [7, 7, 7],       # single regular file
            [12, 12, 12],    # nested directory (skips nested file symlink)
            [7, 7, 0],       # root symlink to file
            [12, 12, 0],     # root symlink to directory
            [0, 0, 0],       # broken root symlink
        ]

        # 2) Both benchmark_perf.py and prune_workspace.py import path_size_bytes from _common
        #    and no longer define duplicate recursive size helpers
        for script_path in (BENCH_SCRIPT, PRUNE_SCRIPT):
            tree = ast.parse(script_path.read_text(encoding="utf-8"), filename=str(script_path))
            imported_from_common: set[str] = set()
            defined_funcs: set[str] = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.ImportFrom) and node.module == "_common":
                    imported_from_common.update(alias.name for alias in node.names)
                elif isinstance(node, ast.FunctionDef):
                    defined_funcs.add(node.name)
            assert "path_size_bytes" in imported_from_common, (
                f"{script_path.name} must import path_size_bytes from _common"
            )
            assert "directory_size_bytes" not in defined_funcs, (
                f"{script_path.name} must not redefine directory_size_bytes"
            )
            assert "_entry_size_bytes" not in defined_funcs, (
                f"{script_path.name} must not redefine _entry_size_bytes"
            )


class TestPytestSwiftCompilerCache:
    def test_swift_cache_key_is_deterministic_and_invalidates_on_any_input_change(self, tmp_path: Path) -> None:
        assert SWIFT_TEST_CACHE_DIR.is_relative_to(APP_DIR / ".build")

        bdir = tmp_path / "debug_build"
        mod_dir = bdir / "IELTSData.swiftmodule"
        mod_dir.mkdir(parents=True)
        mod_file = mod_dir / "arm64-apple-macosx.swiftmodule"
        mod_file.write_bytes(b"swiftmodule-v1")
        lib_file = bdir / "libIELTSData.a"
        lib_file.write_bytes(b"archive-v1")

        src = 'import IELTSData\nprint("ok")\n'
        k1 = compute_swift_cache_key(src, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        k2 = compute_swift_cache_key(src, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        assert k1 == k2

        # Source change invalidates
        k_src = compute_swift_cache_key(src + "// edit\n", modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        assert k_src != k1

        # Compiler flag change invalidates
        k_lib = compute_swift_cache_key(src, modules=("IELTSData",), parse_as_library=True, build_dir=bdir, swift_version="Swift 6.0")
        k_fw = compute_swift_cache_key(src, modules=("IELTSData",), frameworks=("AppKit",), build_dir=bdir, swift_version="Swift 6.0")
        k_ver = compute_swift_cache_key(src, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.1")
        assert len({k1, k_lib, k_fw, k_ver}) == 4

        # Built artifact content change invalidates (including directory-based .swiftmodule!)
        mod_file.write_bytes(b"swiftmodule-v2-changed")
        k_mod = compute_swift_cache_key(src, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        assert k_mod != k1

    def test_swift_cache_normalizes_ephemeral_pytest_basetemp_across_runs(self, tmp_path: Path) -> None:
        assert _SWIFT_CACHE_MAX_ENTRIES >= 128

        bdir = tmp_path / "debug_build"
        (bdir / "IELTSData.swiftmodule").mkdir(parents=True)
        (bdir / "IELTSData.swiftmodule" / "arm64.swiftmodule").write_bytes(b"mod")
        (bdir / "libIELTSData.a").write_bytes(b"lib")

        p1 = "/private/var/folders/d_/8w6ff22d7gn6r0vr84g21d5r0000gn/T/pytest-of-tester/pytest-852/test_demo0/sample.db"
        p2 = "/private/var/folders/d_/8w6ff22d7gn6r0vr84g21d5r0000gn/T/pytest-of-tester/pytest-853/test_demo0/sample.db"
        src1 = (
            "import Foundation\nimport IELTSData\n"
            f'let p = "{p1}"\n'
            f'let raw = #"{p1}"#\n'
        )
        src2 = (
            "import Foundation\nimport IELTSData\n"
            f'let p = "{p2}"\n'
            f'let raw = #"{p1}"#\n'
        )
        norm1, env1 = normalize_swift_source_for_cache(src1)
        norm2, env2 = normalize_swift_source_for_cache(src2)
        assert norm1 == norm2
        assert env1["IELTS_PYTEST_BASETEMP"].endswith("/pytest-852")
        assert env2["IELTS_PYTEST_BASETEMP"].endswith("/pytest-853")
        # Raw strings must NOT be rewritten (Swift raw strings ignore \(...) interpolation)
        assert f'let raw = #"{p1}"#' in norm1
        assert 'IELTS_PYTEST_BASETEMP' in norm1

        k1 = compute_swift_cache_key(norm1, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        k2 = compute_swift_cache_key(norm2, modules=("IELTSData",), build_dir=bdir, swift_version="Swift 6.0")
        assert k1 == k2

        # Sources without `import Foundation` must not be rewritten
        no_found = f'let p = "{p1}"\n'
        nf_norm, nf_env = normalize_swift_source_for_cache(no_found)
        assert nf_norm == no_found and nf_env == {}

        # Custom --basetemp paths (without pytest-of-.../pytest-N) also normalize via tmp_path
        custom1 = Path("/tmp/custom_basetemp_alpha/test_case0")
        custom2 = Path("/tmp/custom_basetemp_beta/test_case0")
        c_src1 = f'import Foundation\nlet p = "{custom1 / "x.db"}"\n'
        c_src2 = f'import Foundation\nlet p = "{custom2 / "x.db"}"\n'
        cn1, ce1 = normalize_swift_source_for_cache(c_src1, tmp_path=custom1)
        cn2, ce2 = normalize_swift_source_for_cache(c_src2, tmp_path=custom2)
        assert cn1 == cn2
        assert ce1["IELTS_PYTEST_TMPDIR"] == str(custom1)
        assert ce2["IELTS_PYTEST_TMPDIR"] == str(custom2)


class TestBlackBoxImportBoundaries:
    def test_harness_config_enforces_pure_black_box_test_boundaries_and_dynamic_import_ban(self) -> None:
        harness_json = REPO_ROOT / ".agents" / "harness.json"
        cfg = json.loads(harness_json.read_text(encoding="utf-8"))

        tb = cfg.get("testBoundaries")
        assert isinstance(tb, dict), "Missing testBoundaries in .agents/harness.json"
        assert tb.get("publicEntries") == [], "testBoundaries.publicEntries must stay [] (pure black-box mode)"
        assert tb.get("forbidPrivateSymbols") is True, "testBoundaries.forbidPrivateSymbols must be true"
        assert {"app/Sources", "scripts"}.issubset(set(tb.get("sourceRoots") or []))
        assert not tb.get("exemptFiles"), "testBoundaries.exemptFiles must stay empty"

        cleanliness = (cfg.get("architecture") or {}).get("coreCleanliness") or []
        tests_entries = [e for e in cleanliness if "tests" in (e.get("paths") or [])]
        assert tests_entries, "Missing architecture.coreCleanliness guard for tests/"
        compiled = [re.compile(pat) for entry in tests_entries for pat in entry.get("forbiddenPatterns") or []]
        assert len(compiled) >= 9

        # Verify compiled guard regexes catch every dynamic Python import bypass and Swift testable import
        required_probes = (
            "import " + "imp" + "ortlib.util",
            "from _frozen_" + "imp" + "ortlib import spec",
            "load_script" + "_module('x', p)",
            "__imp" + "ort__('scripts.init_db')",
            "import " + "run" + "py",
            "sys." + "path.insert(0, 'scripts')",
            "SourceFile" + "Loader('x', 'y')",
            "ex" + "ec(code)",
            "ev" + "al(expr)",
            "@testable " + "import IELTSAppCore",
        )
        for probe in required_probes:
            assert any(rx.search(probe) for rx in compiled), f"tests coreCleanliness missing guard matching {probe!r}"

    def test_swift_test_target_forbids_testable_imports_and_only_links_library_targets(self) -> None:
        swift_tests_dir = APP_DIR / "Tests"
        swift_files = sorted(swift_tests_dir.rglob("*.swift"))
        assert swift_files, "Expected SwiftPM test files under app/Tests/"

        testable_attr_re = re.compile(r"@testable\b")
        offenders: list[str] = []
        for sf in swift_files:
            stripped = strip_swift_comments_and_strings(sf.read_text(encoding="utf-8"))
            for line_no, line in enumerate(stripped.splitlines(), start=1):
                if testable_attr_re.search(line):
                    offenders.append(f"{sf.relative_to(REPO_ROOT)}:{line_no}")
        assert not offenders, (
            f"SwiftPM tests must only import public library APIs (no @testable): {offenders}"
        )

        pkg_text = strip_swift_comments_and_strings((APP_DIR / "Package.swift").read_text(encoding="utf-8"))
        test_target_match = re.search(r"\.testTarget\s*\((.*?)\)", pkg_text, re.DOTALL)
        assert test_target_match is not None, "Expected .testTarget declaration in app/Package.swift"
        test_target_block = test_target_match.group(1)
        assert "IELTSWorkbench" not in test_target_block
        assert "ielts-cli" not in test_target_block

    def test_python_tests_contain_zero_direct_or_dynamic_imports_of_production_sources(self) -> None:
        scripts_dir = REPO_ROOT / "scripts"
        forbidden_roots = {"scripts", "app"} | {p.stem for p in scripts_dir.glob("*.py")}
        forbidden_dynamic_mods = {"imp" + "ortlib", "_frozen_" + "imp" + "ortlib", "run" + "py", "imp"}
        testable_probe_re = re.compile(r"@testable\b")

        violations: list[str] = []
        for py_file in sorted((REPO_ROOT / "tests").rglob("*.py")):
            if "__pycache__" in py_file.parts:
                continue
            rel = str(py_file.relative_to(REPO_ROOT))
            raw = py_file.read_text(encoding="utf-8")
            tree = ast.parse(raw, filename=rel)

            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        top = alias.name.split(".", 1)[0]
                        if top in forbidden_roots or top in forbidden_dynamic_mods:
                            violations.append(f"{rel}:{node.lineno}: import {alias.name}")
                elif isinstance(node, ast.ImportFrom):
                    mod = node.module or ""
                    top = mod.split(".", 1)[0] if mod else ""
                    if top in forbidden_roots or top in forbidden_dynamic_mods:
                        violations.append(f"{rel}:{node.lineno}: from {mod} import ...")
                    elif node.level > 0:
                        for alias in node.names:
                            if alias.name in forbidden_roots:
                                violations.append(f"{rel}:{node.lineno}: relative import {alias.name}")
                elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                    if node.func.id in {"__imp" + "ort__", "ex" + "ec", "ev" + "al", "load_script" + "_module"}:
                        violations.append(f"{rel}:{node.lineno}: call {node.func.id}()")
                elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
                    if node.value.id == "sys" and node.attr == "path":
                        violations.append(f"{rel}:{node.lineno}: sys path mutation")

            if py_file != Path(__file__).resolve():
                for line_no, line in enumerate(raw.splitlines(), start=1):
                    if testable_probe_re.search(line):
                        violations.append(f"{rel}:{line_no}: @testable in Python test")

        assert not violations, "Black-box import boundary violations in tests/:\n" + "\n".join(violations)


HARNESS_JSON = REPO_ROOT / ".agents" / "harness.json"
BASELINE_ROOT_ENTRIES = frozenset(
    {
        ".agents",
        ".gitignore",
        "AGENTS.md",
        "LICENSE",
        "README.md",
        "docs",
        "pyproject.toml",
        "tests",
        "uv.lock",
    }
)
EXCLUDED_LOCAL_DIRS = frozenset(
    {
        ".git",
        ".venv",
        ".pytest_cache",
        "__pycache__",
        ".build",
        ".swiftpm",
    }
)


def _load_harness_config(repo_root: Path = REPO_ROOT) -> dict[str, object]:
    harness_path = repo_root / ".agents" / "harness.json"
    return json.loads(harness_path.read_text(encoding="utf-8"))


def _git_tracked_root_entries(repo_root: Path) -> set[str]:
    res = subprocess.run(
        ["git", "ls-files", "-z"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"git ls-files failed:\n{res.stderr}"
    return {
        entry.split("/", 1)[0]
        for entry in res.stdout.split("\0")
        if entry
    }


def _git_ignored_root_entries(repo_root: Path, candidates: list[Path]) -> set[str]:
    if not candidates:
        return set()
    probes = [f"{p.name}/" if p.is_dir() else p.name for p in candidates]
    res = subprocess.run(
        ["git", "check-ignore", "--stdin", "-z"],
        cwd=str(repo_root),
        input="\0".join(probes) + "\0",
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode in (0, 1), f"git check-ignore failed:\n{res.stderr}"
    return {
        entry.rstrip("/")
        for entry in res.stdout.split("\0")
        if entry
    }


def _find_root_allowlist_violations(repo_root: Path, harness_cfg: dict[str, object]) -> list[str]:
    raw_allowlist = harness_cfg.get("rootAllowlist")
    assert isinstance(raw_allowlist, list), "Missing or invalid rootAllowlist in .agents/harness.json"
    allowed = {str(item).rstrip("/") for item in raw_allowlist} | BASELINE_ROOT_ENTRIES

    disk_entries = [p for p in sorted(repo_root.iterdir()) if p.name not in EXCLUDED_LOCAL_DIRS]
    if (repo_root / ".git").exists():
        tracked_roots = _git_tracked_root_entries(repo_root)
        untracked_entries = [p for p in disk_entries if p.name not in tracked_roots]
        ignored_names = _git_ignored_root_entries(repo_root, untracked_entries)
        candidate_names = sorted((tracked_roots | {p.name for p in disk_entries}) - EXCLUDED_LOCAL_DIRS - ignored_names)
    else:
        candidate_names = sorted(p.name for p in disk_entries)

    return [
        f"{name}: unauthorized root entry (violates .agents/harness.json rootAllowlist)"
        for name in candidate_names
        if name not in allowed
    ]


DOCS_ALLOWLIST_SLOTS: tuple[str, ...] = ("standards", "runbooks")
DOCS_ALLOWLIST_PLACEHOLDERS = frozenset({".gitkeep", ".DS_Store"})


def _git_tracked_rel_paths(repo_root: Path, rel_dir: str) -> set[str]:
    res = subprocess.run(
        ["git", "ls-files", "-z", "--", rel_dir],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"git ls-files failed:\n{res.stderr}"
    return {entry for entry in res.stdout.split("\0") if entry}


def _git_ignored_rel_paths(repo_root: Path, rel_paths: list[str]) -> set[str]:
    if not rel_paths:
        return set()
    res = subprocess.run(
        ["git", "check-ignore", "--stdin", "-z"],
        cwd=str(repo_root),
        input="\0".join(rel_paths) + "\0",
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode in (0, 1), f"git check-ignore failed:\n{res.stderr}"
    return {entry for entry in res.stdout.split("\0") if entry}


def _find_docs_allowlist_violations(repo_root: Path, harness_cfg: dict[str, object]) -> list[str]:
    docs_cfg = harness_cfg.get("docs")
    assert isinstance(docs_cfg, dict), "Missing docs section in .agents/harness.json"
    allowlist = docs_cfg.get("allowlist")
    assert isinstance(allowlist, dict), "Missing docs.allowlist in .agents/harness.json"

    violations: list[str] = []
    has_git = (repo_root / ".git").exists()
    for slot in DOCS_ALLOWLIST_SLOTS:
        raw_allowed = allowlist.get(slot)
        assert isinstance(raw_allowed, list), f"Missing or invalid docs.allowlist.{slot} in .agents/harness.json"
        allowed_files = {str(item).strip("/") for item in raw_allowed}

        slot_dir = repo_root / "docs" / slot
        if slot_dir.is_dir():
            disk_files = [
                p
                for p in _iter_scannable_files(slot_dir)
                if p.name not in DOCS_ALLOWLIST_PLACEHOLDERS
            ]
            if has_git and disk_files:
                tracked = _git_tracked_rel_paths(repo_root, f"docs/{slot}")
                untracked_rel = [
                    p.relative_to(repo_root).as_posix()
                    for p in disk_files
                    if p.relative_to(repo_root).as_posix() not in tracked
                ]
                ignored_rel = _git_ignored_rel_paths(repo_root, untracked_rel)
                disk_files = [
                    p
                    for p in disk_files
                    if p.relative_to(repo_root).as_posix() not in ignored_rel
                ]
            actual_files = {p.relative_to(slot_dir).as_posix() for p in disk_files}
        else:
            actual_files = set()
            if not allowed_files:
                violations.append(f"docs/{slot}: missing docs directory")

        for name in sorted(actual_files - allowed_files):
            violations.append(
                f"docs/{slot}/{name}: unauthorized doc on disk (not in .agents/harness.json docs.allowlist.{slot})"
            )
        for name in sorted(allowed_files - actual_files):
            violations.append(
                f"docs/{slot}/{name}: allowlisted doc missing from disk (declared in .agents/harness.json docs.allowlist.{slot})"
            )
    return violations


def _is_binary_bytes(raw: bytes) -> bool:
    return b"\x00" in raw[:8192]


def _iter_scannable_files(target: Path) -> list[Path]:
    if target.is_file():
        return [target]
    files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(target):
        dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDED_LOCAL_DIRS)
        for filename in sorted(filenames):
            files.append(Path(dirpath) / filename)
    return files


def _find_core_cleanliness_violations(
    repo_root: Path,
    harness_cfg: dict[str, object],
    *,
    require_existing_paths: bool = False,
) -> list[str]:
    arch = harness_cfg.get("architecture")
    assert isinstance(arch, dict), "Missing architecture section in .agents/harness.json"
    cleanliness = arch.get("coreCleanliness")
    assert isinstance(cleanliness, list), "Missing architecture.coreCleanliness in .agents/harness.json"

    violations: list[str] = []
    for entry in cleanliness:
        if not isinstance(entry, dict):
            continue
        raw_paths = entry.get("paths") or []
        paths = [
            str(p)
            for p in raw_paths
            if str(p).rstrip("/") != "tests" and not str(p).startswith("tests/")
        ]
        if not paths:
            continue
        raw_patterns = entry.get("forbiddenPatterns") or []
        compiled = [(str(pat), re.compile(str(pat))) for pat in raw_patterns]

        for rel_path_str in paths:
            target = repo_root / rel_path_str
            if not target.exists():
                if require_existing_paths:
                    violations.append(
                        f"{rel_path_str}:0: configured architecture.coreCleanliness path does not exist"
                    )
                continue

            for file_path in _iter_scannable_files(target):
                raw = file_path.read_bytes()
                if _is_binary_bytes(raw):
                    continue
                try:
                    text = raw.decode("utf-8")
                except UnicodeDecodeError:
                    continue

                rel_file = file_path.relative_to(repo_root).as_posix()
                for line_no, line in enumerate(text.splitlines(), start=1):
                    for pat_str, rx in compiled:
                        if rx.search(line):
                            violations.append(
                                f"{rel_file}:{line_no}: matched architecture.coreCleanliness "
                                f"(paths={paths}) forbiddenPattern /{pat_str}/"
                            )
    return violations


def _strip_swift_comments(source: str) -> str:
    """Strip Swift // line comments and nested /* ... */ block comments while preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if source.startswith("//", i):
            nl = source.find("\n", i)
            if nl == -1:
                break
            out.append("\n")
            i = nl + 1
            continue
        if source.startswith("/*", i):
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source.startswith("/*", i):
                    depth += 1
                    i += 2
                elif source.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
            out.append(" ")
            continue
        if ch == "#":
            hash_end = i
            while hash_end < n and source[hash_end] == "#":
                hash_end += 1
            if hash_end < n and source[hash_end] == '"':
                hashes = hash_end - i
                is_multi = source.startswith('"""', hash_end)
                delim = ('"""' if is_multi else '"') + ("#" * hashes)
                esc_prefix = "\\" + ("#" * hashes)
                start = i
                j = hash_end + (3 if is_multi else 1)
                while j < n:
                    if source.startswith(esc_prefix, j):
                        j += len(esc_prefix) + 1
                        continue
                    if source.startswith(delim, j):
                        j += len(delim)
                        break
                    j += 1
                out.append(source[start:j])
                i = j
                continue
            out.append(source[i:hash_end])
            i = hash_end
            continue
        if ch == '"':
            is_multi = source.startswith('"""', i)
            delim = '"""' if is_multi else '"'
            start = i
            j = i + len(delim)
            while j < n:
                if source[j] == "\\":
                    j = min(n, j + 2)
                    continue
                if source.startswith(delim, j):
                    j += len(delim)
                    break
                j += 1
            out.append(source[start:j])
            i = j
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _find_matching_delimiter(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    i = open_idx
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            is_multi = text.startswith('"""', i)
            delim = '"""' if is_multi else '"'
            i += len(delim)
            while i < n:
                if text[i] == "\\":
                    i = min(n, i + 2)
                    continue
                if text.startswith(delim, i):
                    i += len(delim)
                    break
                i += 1
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def _split_swift_top_level_csv(text: str) -> list[str]:
    parts: list[str] = []
    start = 0
    paren = 0
    bracket = 0
    brace = 0
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            is_multi = text.startswith('"""', i)
            delim = '"""' if is_multi else '"'
            i += len(delim)
            while i < n:
                if text[i] == "\\":
                    i = min(n, i + 2)
                    continue
                if text.startswith(delim, i):
                    i += len(delim)
                    break
                i += 1
            continue
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren -= 1
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket -= 1
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace -= 1
        elif ch == "," and paren == 0 and bracket == 0 and brace == 0:
            segment = text[start:i].strip()
            if segment:
                parts.append(segment)
            start = i + 1
        i += 1
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def _extract_swift_string_literal(expr: str) -> str | None:
    match = re.fullmatch(r'"((?:[^"\\]|\\.)*)"', expr.strip())
    if match is None:
        return None
    return match.group(1)


def _parse_swift_dependency_names(deps_expr: str) -> list[str]:
    expr = deps_expr.strip()
    open_idx = expr.find("[")
    if open_idx == -1:
        return []
    close_idx = _find_matching_delimiter(expr, open_idx, "[", "]")
    if close_idx == -1:
        return []

    deps: list[str] = []
    for item in _split_swift_top_level_csv(expr[open_idx + 1 : close_idx]):
        direct = _extract_swift_string_literal(item)
        if direct is not None:
            deps.append(direct)
            continue
        named_match = re.search(r'\bname\s*:\s*"((?:[^"\\]|\\.)*)"', item)
        if named_match is not None:
            deps.append(named_match.group(1))
    return deps


_SWIFT_TARGET_DECL_RE = re.compile(r"(?<![A-Za-z0-9_])\.(target|executableTarget)\s*\(")


def _parse_swift_package_targets(package_swift_path: Path) -> list[dict[str, object]]:
    stripped = _strip_swift_comments(package_swift_path.read_text(encoding="utf-8"))
    targets: list[dict[str, object]] = []
    pos = 0
    while True:
        match = _SWIFT_TARGET_DECL_RE.search(stripped, pos)
        if match is None:
            break
        kind = match.group(1)
        open_paren = match.end() - 1
        close_paren = _find_matching_delimiter(stripped, open_paren, "(", ")")
        if close_paren == -1:
            break
        body = stripped[open_paren + 1 : close_paren]
        pos = close_paren + 1

        name: str | None = None
        path: str | None = None
        dependencies: list[str] = []
        for arg in _split_swift_top_level_csv(body):
            colon = arg.find(":")
            if colon == -1:
                continue
            label = arg[:colon].strip()
            value = arg[colon + 1 :].strip()
            if label == "name":
                name = _extract_swift_string_literal(value)
            elif label == "path":
                path = _extract_swift_string_literal(value)
            elif label == "dependencies":
                dependencies = _parse_swift_dependency_names(value)

        if name is not None:
            targets.append(
                {
                    "kind": kind,
                    "name": name,
                    "path": path if path is not None else f"Sources/{name}",
                    "dependencies": dependencies,
                }
            )
    return targets


def _find_layer_dependency_violations(
    repo_root: Path,
    harness_cfg: dict[str, object],
    *,
    require_all_layers: bool = False,
) -> list[str]:
    arch = harness_cfg.get("architecture")
    assert isinstance(arch, dict), "Missing architecture section in .agents/harness.json"
    layers = arch.get("layers")
    assert isinstance(layers, list), "Missing architecture.layers in .agents/harness.json"

    layer_by_path: dict[str, dict[str, object]] = {}
    for layer in layers:
        assert isinstance(layer, dict), f"Invalid architecture.layers entry: {layer!r}"
        layer_path = str(layer.get("path") or "").strip("/")
        assert layer_path, f"Missing path in architecture.layers entry: {layer!r}"
        layer_by_path[layer_path] = layer

    package_swift_path = repo_root / "app" / "Package.swift"
    if not package_swift_path.is_file():
        return ["app/Package.swift: missing SwiftPM manifest"]

    parsed_targets = _parse_swift_package_targets(package_swift_path)
    target_to_layer: dict[str, str] = {}
    matched_layer_paths: set[str] = set()
    layer_targets: list[tuple[dict[str, object], dict[str, object], str]] = []

    for target in parsed_targets:
        rel_path = f"app/{str(target['path']).strip('/')}"
        layer = layer_by_path.get(rel_path)
        if layer is None:
            continue
        layer_name = str(layer["name"])
        target_to_layer[str(target["name"])] = layer_name
        matched_layer_paths.add(rel_path)
        layer_targets.append((target, layer, rel_path))

    violations: list[str] = []
    if require_all_layers:
        for layer_path, layer in layer_by_path.items():
            if layer_path not in matched_layer_paths:
                violations.append(
                    f"architecture.layers[{layer['name']}] ({layer_path}): no matching SwiftPM target in app/Package.swift"
                )

    for target, layer, rel_path in layer_targets:
        target_name = str(target["name"])
        src_layer_name = str(layer["name"])
        allowed_layers = {str(dep) for dep in (layer.get("allowImportsFrom") or [])}
        for dep_name in target["dependencies"]:
            dep_str = str(dep_name)
            dep_layer_name = target_to_layer.get(dep_str)
            if dep_layer_name is None:
                violations.append(
                    f"{target_name} ({src_layer_name}, {rel_path}) depends on {dep_str} (unmapped target), "
                    f"not in allowImportsFrom={sorted(allowed_layers)}"
                )
            elif dep_layer_name not in allowed_layers:
                violations.append(
                    f"{target_name} ({src_layer_name}, {rel_path}) depends on {dep_str} ({dep_layer_name}), "
                    f"not in allowImportsFrom={sorted(allowed_layers)}"
                )
    return violations


class TestHarnessArchitectureRules:
    def test_repo_root_entries_comply_with_harness_root_allowlist(self) -> None:
        cfg = _load_harness_config(REPO_ROOT)
        assert cfg.get("rootAllowlist"), "Expected non-empty rootAllowlist in .agents/harness.json"

        violations = _find_root_allowlist_violations(REPO_ROOT, cfg)
        assert not violations, (
            "Repository root violates .agents/harness.json rootAllowlist:\n" + "\n".join(violations)
        )

    def test_docs_standards_and_runbooks_comply_with_harness_allowlist(self) -> None:
        cfg = _load_harness_config(REPO_ROOT)
        violations = _find_docs_allowlist_violations(REPO_ROOT, cfg)
        assert not violations, (
            "docs/standards/ or docs/runbooks/ violates .agents/harness.json docs.allowlist:\n"
            + "\n".join(violations)
        )

    def test_swift_package_targets_comply_with_harness_architecture_layers(self) -> None:
        cfg = _load_harness_config(REPO_ROOT)
        layers = (cfg.get("architecture") or {}).get("layers") or []
        layer_names = {str(entry.get("name")) for entry in layers}
        assert {"data", "web", "views", "app", "corecli"}.issubset(layer_names)

        violations = _find_layer_dependency_violations(REPO_ROOT, cfg, require_all_layers=True)
        assert not violations, (
            "app/Package.swift target dependencies violate .agents/harness.json architecture.layers:\n"
            + "\n".join(violations)
        )

    def test_production_sources_comply_with_harness_core_cleanliness_rules(self) -> None:
        cfg = _load_harness_config(REPO_ROOT)
        cleanliness = (cfg.get("architecture") or {}).get("coreCleanliness") or []
        configured_paths = {
            str(p)
            for entry in cleanliness
            for p in (entry.get("paths") or [])
            if str(p).rstrip("/") != "tests" and not str(p).startswith("tests/")
        }
        assert {"app/Sources/Data", "app/Sources", "scripts"}.issubset(configured_paths)

        violations = _find_core_cleanliness_violations(REPO_ROOT, cfg, require_existing_paths=True)
        assert not violations, (
            "Production sources violate .agents/harness.json architecture.coreCleanliness:\n"
            + "\n".join(violations)
        )

    def test_root_allowlist_detector_catches_unauthorized_entries_and_ignores_caches(self, tmp_path: Path) -> None:
        cfg = _load_harness_config(REPO_ROOT)

        # Populate allowed baseline entries, rootAllowlist dirs, and excluded local caches
        for name in BASELINE_ROOT_ENTRIES:
            target = tmp_path / name
            if name in {".agents", "docs", "tests"}:
                target.mkdir()
            else:
                target.write_text("", encoding="utf-8")
        for allowed_dir in cfg["rootAllowlist"]:
            (tmp_path / str(allowed_dir)).mkdir(exist_ok=True)
        for cache_dir in (".git", ".venv", ".pytest_cache", "__pycache__"):
            (tmp_path / cache_dir).mkdir(exist_ok=True)

        # Initialize a real git repo to exercise git ls-files + git check-ignore paths
        (tmp_path / ".git").rmdir()
        subprocess.run(["git", "init"], cwd=str(tmp_path), check=True, capture_output=True, text=True, timeout=15)
        (tmp_path / ".gitignore").write_text("work/\nartifacts/\n.env\n", encoding="utf-8")
        (tmp_path / "work").mkdir()
        (tmp_path / "artifacts").mkdir()

        assert _find_root_allowlist_violations(tmp_path, cfg) == []

        # Unauthorized untracked file & directory + force-tracked ignored file must all be caught
        (tmp_path / ".swiftlint.yml").write_text("disabled_rules: []\n", encoding="utf-8")
        (tmp_path / "unauthorized_dir").mkdir()
        (tmp_path / ".env").write_text("SECRET=1\n", encoding="utf-8")
        subprocess.run(["git", "add", "-f", ".env"], cwd=str(tmp_path), check=True, capture_output=True, text=True, timeout=15)

        violations = _find_root_allowlist_violations(tmp_path, cfg)
        assert any(".swiftlint.yml" in v and "rootAllowlist" in v for v in violations), violations
        assert any("unauthorized_dir" in v and "rootAllowlist" in v for v in violations), violations
        assert any(".env" in v and "rootAllowlist" in v for v in violations), violations
        assert not any(v.startswith(("work:", "artifacts:", ".venv:", ".pytest_cache:", "__pycache__:")) for v in violations)

        # Updating rootAllowlist in harness config takes effect immediately without code changes
        updated_cfg = dict(cfg)
        updated_cfg["rootAllowlist"] = [*cfg["rootAllowlist"], "unauthorized_dir"]
        updated_violations = _find_root_allowlist_violations(tmp_path, updated_cfg)
        assert not any("unauthorized_dir" in v for v in updated_violations)
        assert any(".swiftlint.yml" in v for v in updated_violations)

    def test_core_cleanliness_detector_catches_data_layer_web_and_koolearn_patterns(self, tmp_path: Path) -> None:
        cfg = _load_harness_config(REPO_ROOT)

        data_dir = tmp_path / "app" / "Sources" / "Data"
        data_dir.mkdir(parents=True)
        (data_dir / "CleanModel.swift").write_text("public struct CleanModel {}\n", encoding="utf-8")
        (data_dir / "BadData.swift").write_text(
            "import Foundation\n"
            "let host = \"https://ielts.koolearn.com/test\"\n"
            "let dom = \"document.querySelector('#q')\"\n"
            "let viewType = \"WKWebView\"\n",
            encoding="utf-8",
        )
        # Binary file and cache dir must not crash or trigger false positives
        (data_dir / "font.ttf").write_bytes(b"\x00\x01\x00\x00WKWebView\xff\xfe")
        cache_dir = data_dir / "__pycache__"
        cache_dir.mkdir()
        (cache_dir / "cached.py").write_text("WKWebView koolearn.com\n", encoding="utf-8")

        violations = _find_core_cleanliness_violations(tmp_path, cfg)
        assert any("app/Sources/Data/BadData.swift:2:" in v and "koolearn" in v for v in violations), violations
        assert any("app/Sources/Data/BadData.swift:3:" in v and "document\\.querySelector" in v for v in violations), violations
        assert any("app/Sources/Data/BadData.swift:4:" in v and "WKWebView" in v for v in violations), violations
        assert not any("CleanModel.swift" in v or "font.ttf" in v or "__pycache__" in v for v in violations)

    def test_core_cleanliness_detector_catches_agy_cli_and_external_llm_api_urls(self, tmp_path: Path) -> None:
        cfg = _load_harness_config(REPO_ROOT)

        app_dir = tmp_path / "app" / "Sources" / "App"
        scripts_dir = tmp_path / "scripts"
        app_dir.mkdir(parents=True)
        scripts_dir.mkdir(parents=True)

        (app_dir / "BadAI.swift").write_text(
            "let ok = true\n"
            "let cmd = \"agy -p review\"\n"
            "let url = \"https://api.openai.com/v1/chat/completions\"\n",
            encoding="utf-8",
        )
        (scripts_dir / "bad_helper.py").write_text(
            "ANTHROPIC = 'https://api.anthropic.com/v1/messages'\n"
            "GEMINI = 'https://generativelanguage.googleapis.com/v1beta/models'\n",
            encoding="utf-8",
        )

        violations = _find_core_cleanliness_violations(tmp_path, cfg)
        assert any("app/Sources/App/BadAI.swift:2:" in v and "agy" in v for v in violations), violations
        assert any("app/Sources/App/BadAI.swift:3:" in v and "api\\.openai\\.com" in v for v in violations), violations
        assert any("scripts/bad_helper.py:1:" in v and "api\\.anthropic\\.com" in v for v in violations), violations
        assert any(
            "scripts/bad_helper.py:2:" in v and "generativelanguage\\.googleapis\\.com" in v
            for v in violations
        ), violations

        # Custom pattern added to harness config takes effect immediately
        custom_cfg = {
            "architecture": {
                "coreCleanliness": [
                    {
                        "paths": ["scripts"],
                        "forbiddenPatterns": ["FORBIDDEN_CUSTOM_TOKEN"],
                    }
                ]
            }
        }
        (scripts_dir / "custom.py").write_text("x = 'FORBIDDEN_CUSTOM_TOKEN'\n", encoding="utf-8")
        custom_violations = _find_core_cleanliness_violations(tmp_path, custom_cfg)
        assert len(custom_violations) == 1
        assert "scripts/custom.py:1:" in custom_violations[0]
        assert "FORBIDDEN_CUSTOM_TOKEN" in custom_violations[0]

    def test_docs_allowlist_detector_catches_unauthorized_and_missing_docs_while_ignoring_gitkeep(
        self, tmp_path: Path
    ) -> None:
        cfg = _load_harness_config(REPO_ROOT)

        standards_dir = tmp_path / "docs" / "standards"
        runbooks_dir = tmp_path / "docs" / "runbooks"
        standards_dir.mkdir(parents=True)
        runbooks_dir.mkdir(parents=True)

        (standards_dir / "ui-design-system.md").write_text("# UI Design System\n", encoding="utf-8")
        (standards_dir / ".DS_Store").write_bytes(b"\x00\x00\x00\x01Bud1")
        (runbooks_dir / ".gitkeep").write_text("", encoding="utf-8")
        (runbooks_dir / "agy-workflow.md").write_text("# AGY Workflow\n", encoding="utf-8")
        (runbooks_dir / "build-and-verify.md").write_text("# Build and Verify\n", encoding="utf-8")

        subprocess.run(["git", "init"], cwd=str(tmp_path), check=True, capture_output=True, text=True, timeout=15)
        (tmp_path / ".gitignore").write_text("*.scratch.md\n.DS_Store\n", encoding="utf-8")
        (standards_dir / "local.scratch.md").write_text("# Ignored scratch\n", encoding="utf-8")

        assert _find_docs_allowlist_violations(tmp_path, cfg) == []

        # Unauthorized top-level and nested docs + missing allowlisted doc must all be detected
        (standards_dir / "rogue-standard.md").write_text("# Rogue\n", encoding="utf-8")
        (standards_dir / "tracked.scratch.md").write_text("# Force-tracked ignored\n", encoding="utf-8")
        subprocess.run(
            ["git", "add", "-f", "docs/standards/tracked.scratch.md"],
            cwd=str(tmp_path),
            check=True,
            capture_output=True,
            text=True,
            timeout=15,
        )
        nested_dir = runbooks_dir / "nested"
        nested_dir.mkdir()
        (nested_dir / "rogue-runbook.md").write_text("# Rogue Runbook\n", encoding="utf-8")
        (runbooks_dir / "agy-workflow.md").unlink()

        violations = _find_docs_allowlist_violations(tmp_path, cfg)
        assert any("docs/standards/rogue-standard.md" in v and "unauthorized" in v for v in violations), violations
        assert any("docs/standards/tracked.scratch.md" in v and "unauthorized" in v for v in violations), violations
        assert any("docs/runbooks/nested/rogue-runbook.md" in v and "unauthorized" in v for v in violations), violations
        assert any("docs/runbooks/agy-workflow.md" in v and "missing from disk" in v for v in violations), violations
        assert not any(".gitkeep" in v or ".DS_Store" in v or "local.scratch.md" in v for v in violations), violations

    def test_layer_dependency_detector_catches_forbidden_swiftpm_dependencies_and_strips_comments(
        self, tmp_path: Path
    ) -> None:
        cfg = _load_harness_config(REPO_ROOT)
        pkg_path = tmp_path / "app" / "Package.swift"
        pkg_path.parent.mkdir(parents=True)

        # Valid manifest with comments (containing decoy dependencies/targets) and non-layer targets
        pkg_path.write_text(
            """// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IELTSWorkbench",
    targets: [
        /* .target(name: "CommentedOut", dependencies: ["IELTSAppCore"], path: "Sources/Data"), */
        .target(
            name: "IELTSData",
            // dependencies: ["IELTSWeb"],
            path: "Sources/Data"
        ),
        .target(
            name: "IELTSWeb",
            dependencies: ["IELTSData"],
            path: "Sources/Web"
        ),
        .target(
            name: "IELTSViews",
            dependencies: ["IELTSData", .target(name: "IELTSWeb")],
            path: "Sources/Views"
        ),
        .target(
            name: "IELTSAppCore",
            dependencies: ["IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Sources/App"
        ),
        .executableTarget(
            name: "IELTSWorkbench",
            dependencies: ["IELTSAppCore"],
            path: "Sources/AppMain"
        ),
        .executableTarget(
            name: "ielts-cli",
            dependencies: ["IELTSData", "IELTSWeb"],
            path: "Sources/CoreCLI"
        ),
        .testTarget(
            name: "IELTSAppCoreTests",
            dependencies: ["IELTSAppCore", "IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Tests/IELTSAppCoreTests"
        ),
    ]
)
""",
            encoding="utf-8",
        )
        assert _find_layer_dependency_violations(tmp_path, cfg, require_all_layers=True) == []

        # Introduce forbidden layer edges in both .target and .executableTarget blocks
        pkg_path.write_text(
            """// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IELTSWorkbench",
    targets: [
        .target(
            name: "IELTSData",
            dependencies: ["IELTSWeb"],
            path: "Sources/Data"
        ),
        .target(
            name: "IELTSWeb",
            dependencies: ["IELTSData"],
            path: "Sources/Web"
        ),
        .target(
            name: "IELTSViews",
            dependencies: ["IELTSData", "IELTSWeb", .target(name: "IELTSAppCore")],
            path: "Sources/Views"
        ),
        .target(
            name: "IELTSAppCore",
            dependencies: ["IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Sources/App"
        ),
        .executableTarget(
            name: "IELTSWorkbench",
            dependencies: ["IELTSAppCore"],
            path: "Sources/AppMain"
        ),
        .executableTarget(
            name: "ielts-cli",
            dependencies: ["IELTSData", "IELTSWeb", "IELTSViews"],
            path: "Sources/CoreCLI"
        ),
        .testTarget(
            name: "IELTSAppCoreTests",
            dependencies: ["IELTSAppCore", "IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Tests/IELTSAppCoreTests"
        ),
    ]
)
""",
            encoding="utf-8",
        )
        violations = _find_layer_dependency_violations(tmp_path, cfg, require_all_layers=True)
        assert any("IELTSData" in v and "IELTSWeb" in v for v in violations), violations
        assert any("IELTSViews" in v and "IELTSAppCore" in v for v in violations), violations
        assert any("ielts-cli" in v and "IELTSViews" in v for v in violations), violations
        assert not any("IELTSWorkbench" in v or "IELTSAppCoreTests" in v for v in violations), violations


