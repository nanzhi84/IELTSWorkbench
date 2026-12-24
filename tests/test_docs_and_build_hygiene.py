from __future__ import annotations

import ast
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

from conftest import (
    APP_DIR,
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
SETUP_CODESIGN_SH = APP_DIR / "scripts" / "setup_local_codesign.sh"
ENTITLEMENTS_PLIST = APP_DIR / "scripts" / "IELTSWorkbench.entitlements"
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
PRUNE_SCRIPT = REPO_ROOT / "scripts" / "prune_workspace.py"
COMMON_SCRIPT = REPO_ROOT / "scripts" / "_common.py"
CAPTURE_SCRIPT = REPO_ROOT / "scripts" / "capture_ui_screenshots.py"
BENCH_SCRIPT = REPO_ROOT / "scripts" / "benchmark_perf.py"

AGENTS_DOC = REPO_ROOT / "AGENTS.md"
README_DOC = REPO_ROOT / "README.md"
BUILD_AND_VERIFY_DOC = REPO_ROOT / "docs" / "runbooks" / "build-and-verify.md"
AGY_WORKFLOW_DOC = REPO_ROOT / "docs" / "runbooks" / "agy-workflow.md"
ADR_0002_DOC = REPO_ROOT / "docs" / "adr" / "0002-koolearn-domain-purifier-and-capture-bridge.md"
ADR_0003_DOC = REPO_ROOT / "docs" / "adr" / "0003-black-box-core-cli-verification.md"
REF_INDEX_DOC = REPO_ROOT / "docs" / "reference" / "INDEX.md"
SCHEMA_V13_DOC = REPO_ROOT / "docs" / "reference" / "schema-v13-canonical-identity-supplement.md"
SCHEMA_V14_DOC = REPO_ROOT / "docs" / "reference" / "schema-v14-observability-supplement.md"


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
            "APP_VERSION",
            "--version",
            "plutil -lint",
            ".github/workflows/release.yml",
            "gh attestation verify",
        ):
            assert required_token in text, f"Missing {required_token!r} in build-and-verify.md"

        agents_text = AGENTS_DOC.read_text(encoding="utf-8")
        assert "APP_VERSION=" in agents_text
        assert "build_app.sh" in agents_text
        assert "plutil -lint" in agents_text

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

    def test_v13_and_v14_reference_supplements_registered_in_index_and_adr_0003_amended(self, tmp_path: Path) -> None:
        _, user_ver, table_count, index_count = _probe_live_schema_metrics(tmp_path)
        assert SCHEMA_V13_DOC.is_file()
        v13_text = SCHEMA_V13_DOC.read_text(encoding="utf-8")
        assert "user_version = 1300" in v13_text
        assert "44 条" in v13_text
        assert "canonical_test_key" in v13_text
        assert "attempt_status" in v13_text

        assert SCHEMA_V14_DOC.is_file()
        v14_text = SCHEMA_V14_DOC.read_text(encoding="utf-8")
        assert f"user_version = {user_ver}" in v14_text
        assert f"{table_count} 张表" in v14_text
        assert f"{index_count} 条" in v14_text
        for required_token in (
            "obs_input_events",
            "obs_audio_events",
            "speaking_audio_takes",
            "无 TTL",
            "ObsSanitizer",
            "ieltsWorkbenchPracticeActivity",
            "obs-inputs",
            "obs-audio-events",
            "speaking-takes",
        ):
            assert required_token in v14_text, f"Missing {required_token!r} in schema-v14-observability-supplement.md"

        index_text = REF_INDEX_DOC.read_text(encoding="utf-8")
        assert "schema-v13-canonical-identity-supplement.md" in index_text
        assert "schema-v14-observability-supplement.md" in index_text

        adr3_text = ADR_0003_DOC.read_text(encoding="utf-8")
        assert "IELTSAppCore" in adr3_text
        assert ".testTarget" in adr3_text
        assert "app/Tests/" in adr3_text
        assert "swift test --package-path app" in adr3_text

        # User explicitly rejected revising ADR-0002; ensure it remains untouched
        if ADR_0002_DOC.is_file():
            adr2_text = ADR_0002_DOC.read_text(encoding="utf-8")
            assert "Amendment" not in adr2_text and "演进修订" not in adr2_text

    def test_top_level_docs_and_runbook_document_swift_test_command_when_test_target_exists(self) -> None:
        pkg_text = strip_swift_comments_and_strings((APP_DIR / "Package.swift").read_text(encoding="utf-8"))
        assert re.search(r"\.testTarget\s*\(", pkg_text) is not None, (
            "Expected .testTarget declaration in app/Package.swift"
        )

        swift_test_cmd = "swift test --package-path app"
        harness_swift_test_cmd = "harness watch --timeout 3m -- swift test --package-path app"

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
        assert 'APP_VERSION="${APP_VERSION:-1.0.0}"' in text
        assert "--version)" in text
        assert "<key>CFBundleShortVersionString</key>\n    <string>${APP_VERSION}</string>" in text
        assert "<key>CFBundleShortVersionString</key>\n    <string>1.0.0</string>" not in text
        assert 'plutil -lint "$CONTENTS_DIR/Info.plist"' in text
        assert 'plutil -extract NSMicrophoneUsageDescription raw "$CONTENTS_DIR/Info.plist"' in text

        res = subprocess.run(["bash", "-n", str(BUILD_APP_SH)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert res.returncode == 0, f"bash -n build_app.sh failed:\n{res.stderr}"

    def test_build_app_script_validates_app_version_cli_and_env(self) -> None:
        help_res = subprocess.run(
            ["bash", str(BUILD_APP_SH), "--help"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert help_res.returncode == 0, help_res.stderr
        assert "--version" in help_res.stdout
        assert "APP_VERSION" in help_res.stdout

        base_env = os.environ.copy()
        for invalid_version in ("v1.2.3", "1.2", "1.2.3-beta.1", "1.2.3;id", "abc"):
            env = base_env.copy()
            env["APP_VERSION"] = invalid_version
            env_res = subprocess.run(
                ["bash", str(BUILD_APP_SH), "--release"],
                cwd=str(REPO_ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert env_res.returncode != 0, f"Expected failure for APP_VERSION={invalid_version!r}"
            assert "Invalid APP_VERSION" in env_res.stderr

            flag_res = subprocess.run(
                ["bash", str(BUILD_APP_SH), "--release", "--version", invalid_version],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert flag_res.returncode != 0, f"Expected failure for --version {invalid_version!r}"
            assert "Invalid APP_VERSION" in flag_res.stderr

        missing_val = subprocess.run(
            ["bash", str(BUILD_APP_SH), "--version"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert missing_val.returncode != 0
        assert "--version requires" in missing_val.stderr

    def test_release_workflow_enforces_least_privilege_and_provenance(self) -> None:
        assert RELEASE_WORKFLOW.is_file(), "Missing .github/workflows/release.yml"
        wf = RELEASE_WORKFLOW.read_text(encoding="utf-8")

        # Triggers: semantic version tags + optional workflow_dispatch dry-run
        assert "'v*.*.*'" in wf or '"v*.*.*"' in wf
        assert "workflow_dispatch:" in wf

        # Top-level least-privilege permissions (contents: read only)
        top_section = wf.split("\njobs:\n", 1)[0]
        assert re.search(r"(?m)^permissions:\s*\n\s+contents:\s*read\s*$", top_section)
        assert ": write" not in top_section

        # Separate build and publish jobs with scoped permissions
        jobs_section = wf.split("\njobs:\n", 1)[1]
        assert "\n  publish:\n" in jobs_section
        build_block, publish_block = jobs_section.split("\n  publish:\n", 1)

        assert re.search(r"permissions:\s*\n\s+contents:\s*read\b", build_block)
        assert ": write" not in build_block
        assert "fetch-depth: 0" in build_block
        assert "bash app/scripts/build_app.sh --release" in build_block
        assert "ditto -c -k --keepParent dist/IELTSWorkbench.app" in build_block
        assert "ditto -c -k --keepParent dist/IELTSWorkbench.app.dSYM" in build_block
        assert "IELTSWorkbench-${APP_VERSION}-macos.app.zip" in build_block
        assert "IELTSWorkbench-${APP_VERSION}-macos.dSYM.zip" in build_block
        assert "shasum -a 256" in build_block
        assert "SHA256SUMS.txt" in build_block
        assert "macos-app" in build_block and "macos-dsym" in build_block

        assert "needs: build" in publish_block
        assert "startsWith(github.ref, 'refs/tags/v')" in publish_block
        assert "contents: write" in publish_block
        assert "id-token: write" in publish_block
        assert "attestations: write" in publish_block
        assert "actions/attest-build-provenance@" in publish_block
        assert "gh release create" in publish_block
        assert "Gatekeeper" in publish_block

        # Guardrail: never interpolate github.ref_name or inputs.* directly inside shell run: blocks
        for run_match in re.finditer(r"(?m)^(\s*)run:\s*\|\n((?:\1[ \t]+.*\n|\n)*)", wf):
            run_body = run_match.group(2)
            assert "${{ github.ref_name }}" not in run_body, "Direct github.ref_name interpolation in run: script"
            assert "${{ inputs." not in run_body, "Direct inputs.* interpolation in run: script"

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
            assert "STALE_APP_ENV_KEYS" in imported_from_common, f"{script_path.name} must import STALE_APP_ENV_KEYS from _common"
            assert "WINDOW_PROBE_SWIFT" in imported_from_common, f"{script_path.name} must import WINDOW_PROBE_SWIFT from _common"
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
