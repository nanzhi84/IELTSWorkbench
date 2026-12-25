from __future__ import annotations

import pytest

from conftest import APP_SOURCES, extract_method_body
from test_design_system_lint import strip_swift_comments_and_strings

BACKUP_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+BackupAndLint.swift"
MIGRATION_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+SchemaMigration.swift"


@pytest.mark.linux_fast
class TestBackupLockDecouplingAndParallelHashingContracts:
    def test_create_backup_snapshot_releases_perform_read_before_finalization(self) -> None:
        raw = BACKUP_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        snapshot_body = extract_method_body(
            code,
            r"public func createBackupSnapshot\(.*?onBeforeBuildManifest.*?\)\s*throws\s*->\s*DatabaseBackupSnapshotResult\s*\{",
        )
        assert "performRead" in snapshot_body
        assert "createSQLiteBackupSnapshotUnlocked" in snapshot_body
        assert "finalizeBackupSnapshot" in snapshot_body
        assert "buildAttachmentsManifest" not in snapshot_body
        assert "pruneOldBackups" not in snapshot_body

        read_idx = snapshot_body.index("performRead")
        finalize_idx = snapshot_body.index("finalizeBackupSnapshot")
        assert read_idx < finalize_idx

        sqlite_phase_body = extract_method_body(
            code,
            r"internal func createSQLiteBackupSnapshotUnlocked\([^)]*\)\s*throws\s*->\s*PendingBackupSnapshot\s*\{",
        )
        assert "runOnlineSQLiteBackup" in sqlite_phase_body
        assert "rename(" in sqlite_phase_body
        assert "buildAttachmentsManifest" not in sqlite_phase_body
        assert "pruneOldBackups" not in sqlite_phase_body

        finalize_body = extract_method_body(
            code,
            r"internal func finalizeBackupSnapshot\(.*?\)\s*throws\s*->\s*DatabaseBackupSnapshotResult\s*\{",
        )
        assert "buildAttachmentsManifest" in finalize_body
        assert "pruneOldBackups" in finalize_body
        assert "performRead" not in finalize_body
        assert "writeQueue" not in finalize_body

    def test_schema_migration_completes_pre_migration_backup_before_transaction(self) -> None:
        raw = MIGRATION_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        open_body = extract_method_body(code, r"internal func openAndInitialize\(\)\s*throws\s*\{")
        assert "writeQueue.sync" in open_body
        assert "finalizeBackupSnapshot" not in open_body

        ensure_body = extract_method_body(
            code,
            r"internal func ensureSchemaUnlocked\([^)]*\)\s*throws\s*\{",
        )
        assert "createBackupSnapshotUnlocked" in ensure_body
        assert ensure_body.index("createBackupSnapshotUnlocked") < ensure_body.index("inTransaction(")

    def test_build_attachments_manifest_single_base_prefix_bounded_parallelism_and_partial_cache_eviction(self) -> None:
        raw = BACKUP_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        manifest_body = extract_method_body(
            code,
            r"public static func buildAttachmentsManifest\(.*?\)\s*->\s*AttachmentBackupManifest\s*\{",
        )
        assert manifest_body.count("dbParentURL.resolvingSymlinksInPath()") == 1
        assert "attachmentHashMaxWorkers" in manifest_body
        assert "attachmentHashQueue.async" in manifest_body
        assert "DispatchGroup()" in manifest_body
        assert "group.wait()" in manifest_body

        fstat_body = extract_method_body(
            code,
            r"private static func sha256HexWithStat\([^)]*\)\s*throws\s*->\s*HashedFileSnapshot\s*\{",
        )
        assert "fstat(" in fstat_body
        assert "bytesRead == stSize" in fstat_body

        cache_state_body = extract_method_body(code, r"public struct AttachmentHashCacheState:\s*Sendable\s*\{")
        assert "evictOldest" in cache_state_body
        assert "insertBatch" in cache_state_body
        assert "removeValue(forKey:" in cache_state_body
