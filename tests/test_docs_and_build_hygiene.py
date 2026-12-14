from __future__ import annotations

import hashlib
import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest

from conftest import (
    APP_DIR,
    REPO_ROOT,
    SWIFT_TEST_CACHE_DIR,
    _SWIFT_CACHE_MAX_ENTRIES,
    compute_swift_cache_key,
    load_script_module,
    normalize_swift_source_for_cache,
)

INIT_DB_MOD = load_script_module("init_db_hygiene", REPO_ROOT / "scripts" / "init_db.py")
COMMON_MOD = load_script_module("_common_hygiene", REPO_ROOT / "scripts" / "_common.py")
CAPTURE_MOD = load_script_module("capture_ui_hygiene", REPO_ROOT / "scripts" / "capture_ui_screenshots.py")
BENCH_MOD = load_script_module("benchmark_perf_hygiene", REPO_ROOT / "scripts" / "benchmark_perf.py")
PRUNE_MOD = load_script_module("prune_workspace_hygiene", REPO_ROOT / "scripts" / "prune_workspace.py")

BUILD_APP_SH = APP_DIR / "scripts" / "build_app.sh"
SETUP_CODESIGN_SH = APP_DIR / "scripts" / "setup_local_codesign.sh"
ENTITLEMENTS_PLIST = APP_DIR / "scripts" / "IELTSWorkbench.entitlements"
PRUNE_SCRIPT = REPO_ROOT / "scripts" / "prune_workspace.py"

BUILD_AND_VERIFY_DOC = REPO_ROOT / "docs" / "runbooks" / "build-and-verify.md"
AGY_WORKFLOW_DOC = REPO_ROOT / "docs" / "runbooks" / "agy-workflow.md"
ADR_0002_DOC = REPO_ROOT / "docs" / "adr" / "0002-koolearn-domain-purifier-and-capture-bridge.md"
ADR_0003_DOC = REPO_ROOT / "docs" / "adr" / "0003-black-box-core-cli-verification.md"
REF_INDEX_DOC = REPO_ROOT / "docs" / "reference" / "INDEX.md"
SCHEMA_V13_DOC = REPO_ROOT / "docs" / "reference" / "schema-v13-canonical-identity-supplement.md"
SCHEMA_V14_DOC = REPO_ROOT / "docs" / "reference" / "schema-v14-observability-supplement.md"


class TestSchemaAndDocsAlignment:
    def test_build_and_verify_doc_matches_init_db_schema_version_and_index_count(self) -> None:
        text = BUILD_AND_VERIFY_DOC.read_text(encoding="utf-8")
        schema_ver = INIT_DB_MOD.SCHEMA_VERSION
        user_ver = INIT_DB_MOD.USER_VERSION
        table_count = len(INIT_DB_MOD.TABLE_SCHEMAS)
        index_count = len(INIT_DB_MOD.INDEX_DEFINITIONS)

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

    def test_agy_workflow_doc_aligned_to_v14_and_documents_agy_lint(self) -> None:
        text = AGY_WORKFLOW_DOC.read_text(encoding="utf-8")
        assert f"Schema v{INIT_DB_MOD.SCHEMA_VERSION}" in text
        assert f"user_version = {INIT_DB_MOD.USER_VERSION}" in text
        assert "Schema v12.0" not in text
        assert "user_version = 1300" not in text
        assert "ielts-cli agy-lint" in text
        assert "ielts-cli db-backup" in text
        assert "ielts-cli db-verify-backup" in text
        assert "ielts-cli obs-inputs" in text
        assert "ielts-cli obs-audio-events" in text
        assert "ielts-cli speaking-takes" in text

    def test_v13_and_v14_reference_supplements_registered_in_index_and_adr_0003_amended(self) -> None:
        assert SCHEMA_V13_DOC.is_file()
        v13_text = SCHEMA_V13_DOC.read_text(encoding="utf-8")
        assert "user_version = 1300" in v13_text
        assert "44 条" in v13_text
        assert "canonical_test_key" in v13_text
        assert "attempt_status" in v13_text

        assert SCHEMA_V14_DOC.is_file()
        v14_text = SCHEMA_V14_DOC.read_text(encoding="utf-8")
        assert f"user_version = {INIT_DB_MOD.USER_VERSION}" in v14_text
        assert f"{len(INIT_DB_MOD.TABLE_SCHEMAS)} 张表" in v14_text
        assert f"{len(INIT_DB_MOD.INDEX_DEFINITIONS)} 条" in v14_text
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

        res = subprocess.run(["bash", "-n", str(BUILD_APP_SH)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert res.returncode == 0, f"bash -n build_app.sh failed:\n{res.stderr}"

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

        res = subprocess.run(["bash", "-n", str(SETUP_CODESIGN_SH)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert res.returncode == 0, f"bash -n setup_local_codesign.sh failed:\n{res.stderr}"


class TestSharedPlumbingAndWorkspacePruner:
    def test_shared_env_keys_and_window_probe_deduplicated_across_scripts(self) -> None:
        assert "IELTS_DASHBOARD_SKILL" in COMMON_MOD.STALE_APP_ENV_KEYS
        assert CAPTURE_MOD._STALE_ENV_KEYS == COMMON_MOD.STALE_APP_ENV_KEYS
        assert BENCH_MOD._STALE_APP_ENV_KEYS == COMMON_MOD.STALE_APP_ENV_KEYS
        assert CAPTURE_MOD._WINDOW_PROBE_SWIFT == COMMON_MOD.WINDOW_PROBE_SWIFT
        assert BENCH_MOD._NATIVE_WINDOW_PROBE_SWIFT == COMMON_MOD.WINDOW_PROBE_SWIFT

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

        # Protected data/ files untouched byte-for-byte
        for rel, before_sha in data_hashes_before.items():
            assert hashlib.sha256((ws / rel).read_bytes()).hexdigest() == before_sha

        # Safety guard refuses data/ or .gitkeep directly
        with pytest.raises(ValueError):
            PRUNE_MOD._assert_safe_prune_target(db_file, ws)
        with pytest.raises(ValueError):
            PRUNE_MOD._assert_safe_prune_target(ws / "artifacts" / ".gitkeep", ws)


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
