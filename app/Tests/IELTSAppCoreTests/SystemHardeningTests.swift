import CryptoKit
import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSWeb

final class SystemHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-system-hardening-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func executeRawSQL(at dbPath: String, sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath): \(msg)")
            return
        }
        defer { sqlite3_close_v2(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if execRC != SQLITE_OK {
            let desc = errMsg.map { String(cString: $0) } ?? "rc=\(execRC)"
            sqlite3_free(errMsg)
            XCTFail("SQLite exec failed (\(sql)): \(desc)")
        }
    }

    func testPreV13AutoBackupAttachmentsManifestAndVerifyBackupSnapshot() throws {
        let dbURL = tempDir.appendingPathComponent("upgrade_test.db")
        do {
            let db = try DatabaseManager(path: dbURL.path)
            _ = try db.attachmentStore.saveAttachment(
                data: Data("sample-audio-bytes-for-manifest".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            let explicitBackup = try db.createBackupSnapshot(prefix: "manual-snap", keepCount: 5)
            XCTAssertTrue(FileManager.default.fileExists(atPath: explicitBackup.backup_path))
            let expectedManifestPath = DatabaseManager.attachmentsManifestPath(forBackup: explicitBackup.backup_path)
            XCTAssertEqual(explicitBackup.manifest_path, expectedManifestPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: expectedManifestPath))
            XCTAssertEqual(explicitBackup.attachment_count, 1)

            let verification = try DatabaseManager.verifyBackupSnapshot(at: explicitBackup.backup_path)
            XCTAssertTrue(verification.ok, "Backup verification failed: \(verification.errors)")
            XCTAssertTrue(verification.quick_check_ok)
            XCTAssertEqual(verification.foreign_key_violations, 0)
            XCTAssertEqual(verification.table_count, 18)
            XCTAssertTrue(verification.missing_tables.isEmpty)
            XCTAssertTrue(verification.manifest_present)
            XCTAssertTrue(verification.manifest_valid)
        }

        // Simulate a v12 database (user_version = 1200) and reopen to trigger pre-v1400 auto-backup.
        try executeRawSQL(at: dbURL.path, sql: "PRAGMA user_version = 1200;")
        let migrated = try DatabaseManager(path: dbURL.path)

        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1400)

        let backupsDir = tempDir.appendingPathComponent("backups", isDirectory: true)
        let backupFiles = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
        let preV14Backups = backupFiles.filter {
            $0.lastPathComponent.hasPrefix("pre-v1400-") && $0.pathExtension == "db"
        }
        XCTAssertEqual(preV14Backups.count, 1, "Expected 1 automatic pre-v1400 backup before migration")

        let preV14BackupPath = preV14Backups[0].path
        let preV14ManifestPath = DatabaseManager.attachmentsManifestPath(forBackup: preV14BackupPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preV14ManifestPath))

        let preV14Verification = try DatabaseManager.verifyBackupSnapshot(at: preV14BackupPath)
        XCTAssertTrue(preV14Verification.ok, "Pre-v1400 auto-backup failed verification: \(preV14Verification.errors)")
        XCTAssertEqual(preV14Verification.user_version, 1200)
        XCTAssertTrue(preV14Verification.manifest_present)
        XCTAssertTrue(preV14Verification.manifest_valid)
    }

    func testAgyLintValidVsInvalidJSONAndScoreBounds() throws {
        let dbURL = tempDir.appendingPathComponent("agy_lint_test.db")
        let db = try DatabaseManager(path: dbURL.path)

        let cleanReport = try db.runAgyLint()
        XCTAssertTrue(cleanReport.ok, "Empty fresh DB must pass agy-lint: \(cleanReport.issues)")
        XCTAssertEqual(cleanReport.error_count, 0)

        // Inject invalid JSON and out-of-bounds band score into writing_submissions.
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, essay_text, word_count,
                duration_sec, status, band_overall, review_json
            ) VALUES (
                '2026-12-01', 'task2', '剑18 Test 1 Task 2', 'Prompt', 'Essay body.', 2,
                600, 'graded', 12.5, '{invalid-json'
            );
            """
        )

        let badReport = try db.runAgyLint()
        XCTAssertFalse(badReport.ok)
        XCTAssertGreaterThanOrEqual(badReport.error_count, 2)
        let writingIssues = badReport.issues.filter { $0.table == "writing_submissions" }
        XCTAssertTrue(writingIssues.contains { $0.field == "review_json" }, "Expected review_json lint issue")
        XCTAssertTrue(writingIssues.contains { $0.field == "band_overall" }, "Expected band_overall bounds issue")
    }

    func testObservabilityRecorderSingleEntryRingBufferAndCap() throws {
        let dbURL = tempDir.appendingPathComponent("obs_ring_test.db")
        let db = try DatabaseManager(path: dbURL.path)

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-ring-test",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )

        recorder.recordUIEvent(
            type: .uiError,
            entityType: "practice",
            entityId: "err_net",
            meta: ["source": "practice", "code": "NET_503", "message": "Koolearn endpoint timed out"]
        )

        let single = recorder.recentErrorEvents(limit: 20)
        XCTAssertEqual(single.count, 1, ".uiError must push exactly 1 entry into recentErrors ring buffer")
        XCTAssertEqual(single[0].source, "practice")
        XCTAssertEqual(single[0].code, "NET_503")
        XCTAssertEqual(single[0].message, "Koolearn endpoint timed out")

        for i in 1...35 {
            recorder.recordRecentError(source: "unit", code: "E\(i)", message: "Error #\(i)")
        }
        let capped = recorder.recentErrorEvents(limit: 50)
        XCTAssertEqual(capped.count, 30, "Ring buffer must cap at 30 entries")
        XCTAssertEqual(capped.first?.code, "E35", "Recent errors must be returned newest-first")
        XCTAssertEqual(capped.last?.code, "E6")
    }

    func testKoolearnWebControllerIPCOriginAndNavigationDecisions() {
        let koolearnMainHTTPS = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "ielts.koolearn.com",
            url: URL(string: "https://ielts.koolearn.com/practice/")
        )
        let koolearnSubframe = WebScriptMessageOrigin(
            isMainFrame: false, scheme: "https", host: "ielts.koolearn.com",
            url: URL(string: "https://ielts.koolearn.com/practice/")
        )
        let koolearnHTTP = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "http", host: "ielts.koolearn.com",
            url: URL(string: "http://ielts.koolearn.com/practice/")
        )
        let foreignOrigin = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "evil.example.com",
            url: URL(string: "https://evil.example.com/")
        )
        let loginAuthOrigin = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "login.koolearn.com",
            url: URL(string: "https://login.koolearn.com/sso/login")
        )

        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnMainHTTPS))
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchSelection", origin: koolearnMainHTTPS))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnSubframe))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnHTTP))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: foreignOrigin))

        // Auth hosts may emit loginState, never capture/clip payloads.
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchLoginState", origin: loginAuthOrigin))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: loginAuthOrigin))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "unknownChannel", origin: koolearnMainHTTPS))

        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/"),
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .allow
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://external.example.com/help"),
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .openExternally
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://untrusted.example.com/redirect"),
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "file:///etc/passwd"),
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .cancel
        )
    }

    func testAdBlockRulesContentHashIdentifierAndADR0002Compliance() throws {
        let json = try XCTUnwrap(AdBlockRules.rulesJSON, "AdBlockRules.rulesJSON must be non-nil")
        XCTAssertTrue(AdBlockRules.identifier.hasPrefix("com.ieltsworkbench.koolearn.adblock."))
        XCTAssertEqual(AdBlockRules.identifier, AdBlockRules.contentIdentifier(forRulesJSON: json))
        XCTAssertNotEqual(
            AdBlockRules.contentIdentifier(forRulesJSON: json),
            AdBlockRules.contentIdentifier(forRulesJSON: "[]")
        )

        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        let rules = try XCTUnwrap(parsed)
        XCTAssertFalse(rules.isEmpty)

        // ADR-0002: zero Koolearn wordbook/dictionary network-blocking rules.
        let blockedFilters = rules.compactMap { rule -> String? in
            let action = (rule["action"] as? [String: Any])?["type"] as? String
            guard action == "block" else { return nil }
            return (rule["trigger"] as? [String: Any])?["url-filter"] as? String
        }
        for filter in blockedFilters {
            let lower = filter.lowercased()
            XCTAssertFalse(lower.contains("wordbook"), "Unexpected Koolearn wordbook network block: \(filter)")
            XCTAssertFalse(lower.contains("dict"), "Unexpected Koolearn dictionary network block: \(filter)")
        }
    }

    func testAttachmentStoreStreamingAtomicCommitAndADR0005SafeTTLPrune() throws {
        let dbURL = tempDir.appendingPathComponent("attachments_test.db")
        let store = AttachmentStore(databasePath: dbURL.path)
        let now = Date()

        // 1. Streaming atomic commit
        let payload = Data("streamed-listening-audio-payload-12345".utf8)
        let tmpURL = try store.prepareStreamingTempFileURL(prefix: "stream")
        try payload.write(to: tmpURL)
        let digest = SHA256.hash(data: payload)
        let remoteKeepFresh = "https://chuguo-cos.koocdn.com/ielts/fresh_prefetch.mp3"

        let freshRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpURL,
            sha256Digest: digest,
            byteCount: Int64(payload.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteKeepFresh,
            now: now
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpURL.path), "Temp file must be atomically moved on commit")
        let resolvedFresh = try XCTUnwrap(store.existingFileURL(forRelativePath: freshRel))
        XCTAssertEqual(try Data(contentsOf: resolvedFresh), payload)
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: remoteKeepFresh, now: now), freshRel)
        XCTAssertNotNil(store.cachedMediaLastAccessedAt(forRemoteURL: remoteKeepFresh))

        // 2. Two older cached files: one referenced by remote URL (ADR-0005), one completely unreferenced.
        let oldTime = now.addingTimeInterval(-(AttachmentStore.defaultStalePrefetchTTL + 3600))
        let remoteReferenced = "https://chuguo-cos.koocdn.com/ielts/remote_referenced.mp3"
        let remoteOrphan = "https://chuguo-cos.koocdn.com/ielts/stale_orphan.mp3"

        let tmpRef = try store.prepareStreamingTempFileURL(prefix: "ref")
        let refBytes = Data("remote-referenced-audio-payload".utf8)
        try refBytes.write(to: tmpRef)
        let refRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpRef,
            sha256Digest: SHA256.hash(data: refBytes),
            byteCount: Int64(refBytes.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteReferenced,
            now: oldTime
        )

        let tmpOrphan = try store.prepareStreamingTempFileURL(prefix: "orphan")
        let orphanBytes = Data("stale-unreferenced-prefetch-payload".utf8)
        try orphanBytes.write(to: tmpOrphan)
        let orphanRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpOrphan,
            sha256Digest: SHA256.hash(data: orphanBytes),
            byteCount: Int64(orphanBytes.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteOrphan,
            now: oldTime
        )

        // Backdate on-disk mtimes for the two older files so minimumAgeSeconds allows eviction of true orphans.
        for rel in [refRel, orphanRel] {
            if let fileURL = store.resolveAbsoluteURL(forRelativePath: rel) {
                try FileManager.default.setAttributes([.modificationDate: oldTime], ofItemAtPath: fileURL.path)
            }
        }

        let prunedCount = store.pruneOrphanAttachments(
            referencedPaths: [],
            referencedRemoteURLs: [remoteReferenced],
            minimumAgeSeconds: 60,
            stalePrefetchTTL: AttachmentStore.defaultStalePrefetchTTL,
            now: now
        )

        XCTAssertEqual(prunedCount, 1, "Only the stale completely-unreferenced orphan should be pruned")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: freshRel), "Fresh prefetch within TTL must be preserved")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: refRel), "File referenced by remote URL must be preserved (ADR-0005)")
        XCTAssertNil(store.existingFileURL(forRelativePath: orphanRel), "Stale unreferenced orphan must be pruned")
    }

    func testKoolearnMediaDownloaderPriorityPromotionAndAuthRefreshBeforeCooldown() async {
        let promo = await KoolearnMediaDownloader.verifySingleFlightPriorityPromotion()
        XCTAssertTrue(promo.promotedBeforeBlockerFinished, "userSave joining proactivePrefetch must promote immediately")
        XCTAssertEqual(promo.userSaveResult, "attachments/audio/promoted_ok.mp3")
        XCTAssertEqual(promo.totalAttempts, 1, "Single-flight deduplication must execute only 1 download attempt")

        let auth = await KoolearnMediaDownloader.verifyAuthRefreshBeforeCooldown()
        XCTAssertTrue(auth.succeededAfterRefresh, "401/403 must refresh WebKit cookies once and succeed")
        XCTAssertEqual(auth.refreshCalls, 1)
        XCTAssertFalse(auth.gateInCooldownAfterSuccess, "Recovered auth refresh must not trip proactive cooldown")
    }

    func testObsSanitizerPreservesDomainKeysAndRedactsSecretsOnly() {
        let meta: [String: String] = [
            "drill_session_id": "ds-101",
            "speaking_session_id": "ss-202",
            "play_session_id": "ps-303",
            "session_id": "sess-404",
            "user_answer": "renewable energy",
            "user_input": "mitigate carbon emissions",
            "user_transcript": "I lived in Shanghai for five years.",
            "shortcut_key": "cmd+1",
            "field_key": "q_14_blank",
            "passage_key": "read:4220",
            "password": "hunter2",
            "auth_token": "tok_secret_123",
            "session_token": "st_secret_456",
            "session_cookie": "sc_secret_789",
            "api_key": "ak_secret_000",
            "xdf_sid": "sid_secret_111",
            "credit_card": "4111-1111-1111-1111",
            "sms_code": "839201",
        ]
        let sanitized = ObsSanitizer.sanitizeMetaDictionary(meta) ?? [:]
        for preserved in [
            "drill_session_id", "speaking_session_id", "play_session_id", "session_id",
            "user_answer", "user_input", "user_transcript", "shortcut_key", "field_key", "passage_key",
        ] {
            XCTAssertEqual(sanitized[preserved], meta[preserved], "Expected \(preserved) to be preserved without redaction")
        }
        for redacted in [
            "password", "auth_token", "session_token", "session_cookie",
            "api_key", "xdf_sid", "credit_card", "sms_code",
        ] {
            XCTAssertEqual(sanitized[redacted], "REDACTED", "Expected \(redacted) to be redacted")
        }
        let longEssay = String(repeating: "session=keep user=alice ", count: 50)
        XCTAssertGreaterThan(longEssay.count, 512)
        XCTAssertEqual(ObsSanitizer.capLearningContent(longEssay), longEssay, "Learning content >512 chars must not be truncated or redacted")
    }

    func testObsSanitizerDefaultRedactsUnmatchedKeysAndRelativeURLQueries() {
        let meta: [String: String] = [
            "endpoint": "https://example.invalid/api?token=DUMMY_MARKER_TOKEN&id=4220",
            "relative_endpoint": "/api/submit?xdf_sid=DUMMY_MARKER_SID&id=4220&tab=passage2#access_token=DUMMY_FRAG&section=1",
            "note": "Bearer DUMMY_MARKER_BEARER",
            "label": "user@example.invalid",
            "field_key": "contact 13812345678 q_14_blank",
            "passage_key": "read:4220",
            "question_code": "W_8801",
            "biz_status": "ERR_NET",
        ]
        let sanitized = ObsSanitizer.sanitizeMetaDictionary(meta) ?? [:]

        let endpoint = sanitized["endpoint"] ?? ""
        XCTAssertFalse(endpoint.contains("DUMMY_MARKER_TOKEN"), "Absolute URL query secret in endpoint must be redacted")
        XCTAssertTrue(endpoint.contains("token=REDACTED"))
        XCTAssertTrue(endpoint.contains("id=4220"), "Non-secret query parameter must be preserved")

        let relEndpoint = sanitized["relative_endpoint"] ?? ""
        XCTAssertFalse(relEndpoint.contains("DUMMY_MARKER_SID"), "Relative URL query secret must be redacted")
        XCTAssertFalse(relEndpoint.contains("DUMMY_FRAG"), "Relative URL fragment secret must be redacted")
        XCTAssertTrue(relEndpoint.contains("xdf_sid=REDACTED"))
        XCTAssertTrue(relEndpoint.contains("id=4220"), "Non-secret relative query param id must be preserved")
        XCTAssertTrue(relEndpoint.contains("tab=passage2"), "Non-secret relative query param tab must be preserved")
        XCTAssertTrue(relEndpoint.contains("section=1"), "Non-secret fragment param must be preserved")

        XCTAssertEqual(sanitized["note"], "Bearer REDACTED")
        XCTAssertEqual(sanitized["label"], "[REDACTED_EMAIL]")
        XCTAssertEqual(sanitized["field_key"], "contact [REDACTED_PHONE] q_14_blank")

        // Benign unmatched domain keys must remain intact.
        XCTAssertEqual(sanitized["passage_key"], "read:4220")
        XCTAssertEqual(sanitized["question_code"], "W_8801")
        XCTAssertEqual(sanitized["biz_status"], "ERR_NET")
    }

    func testObsSanitizerMetaJSONAndRecorderDraftOverloadsRedactSecrets() async throws {
        // 1. Direct sanitizeMetaJSON verification (nested objects, arrays, sensitive keys, empty objects, idempotency).
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON(nil))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON(""))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON("{}"))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON("  {   }  "))

        let rawNestedJSON = """
        {
            "endpoint": "/api/submit?token=DUMMY_MARKER_TOKEN&id=4220",
            "note": "Bearer DUMMY_MARKER_BEARER",
            "label": "user@example.invalid",
            "auth_token": "DUMMY_SECRET_KEY_VALUE",
            "nested": {
                "field_key": "phone 13812345678",
                "items": ["https://example.invalid/x?secret=DUMMY_ARR_SECRET&keep=1", "ok"]
            },
            "passage_key": "read:4220",
            "count": 3
        }
        """
        let cleanJSON = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(rawNestedJSON))
        for secret in ["DUMMY_MARKER_TOKEN", "DUMMY_MARKER_BEARER", "user@example.invalid", "DUMMY_SECRET_KEY_VALUE", "13812345678", "DUMMY_ARR_SECRET"] {
            XCTAssertFalse(cleanJSON.contains(secret), "Secret \(secret) must not appear in sanitized metaJSON: \(cleanJSON)")
        }
        XCTAssertTrue(cleanJSON.contains("id=4220"))
        XCTAssertTrue(cleanJSON.contains("keep=1"))
        XCTAssertTrue(cleanJSON.contains("read:4220"))
        XCTAssertEqual(ObsSanitizer.sanitizeMetaJSON(cleanJSON), cleanJSON, "sanitizeMetaJSON must be idempotent")

        // 2. End-to-end verification across ObservabilityRecorder draft overloads persisted to SQLite.
        let dbURL = tempDir.appendingPathComponent("obs_raw_meta_json_sanitize.db")
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-raw-meta-json"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let rawDraftMeta = #"{"endpoint":"https://example.invalid/api?token=DUMMY_MARKER_TOKEN&id=4220","note":"Bearer DUMMY_MARKER_BEARER","label":"user@example.invalid","field_key":"13812345678","passage_key":"read:4220"}"#
        let longEssay = "Academic essay discussing privacy and emails like student@example.com. "
            + String(repeating: "Furthermore, clean energy policy matters. ", count: 16)
        XCTAssertGreaterThan(longEssay.count, 512)

        recorder.recordUIEvent(ObsUIEventDraft(
            sessionId: sessionId,
            rawEventType: ObsUIEventType.webSubmit.rawValue,
            entityType: "koolearn_reading",
            entityId: "4220",
            metaJSON: rawDraftMeta
        ))
        recorder.recordInputEvent(ObsInputEventDraft(
            sessionId: sessionId,
            source: "koolearn_web",
            surface: "koolearn.writing",
            fieldName: "web_draft_snapshot",
            action: "draft_snapshot",
            entityType: "koolearn_writing",
            entityId: "8801",
            contentText: longEssay,
            metaJSON: rawDraftMeta
        ))
        recorder.recordAudioEvent(ObsAudioEventDraft(
            sessionId: sessionId,
            playSessionId: "ps-raw-1",
            action: .play,
            metaJSON: rawDraftMeta
        ))
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            sessionId: sessionId,
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&token=DUMMY_CAPTURE_TOKEN",
            pageKind: "reading_result",
            outcome: .saved,
            metaJSON: rawDraftMeta
        ))
        recorder.recordPerfSample(ObsPerfSampleDraft(
            sessionId: sessionId,
            sampleKind: .trace,
            metricName: ObsPerfMetricName.spanDurationMs,
            value: 14.5,
            unit: "ms",
            metaJSON: rawDraftMeta
        ))

        _ = await recorder.flushNow()

        func assertRedactedMetaJSON(_ metaJSON: String?, label: String) {
            let meta = metaJSON ?? ""
            XCTAssertFalse(meta.isEmpty, "\(label) meta_json must be non-empty")
            for secret in ["DUMMY_MARKER_TOKEN", "DUMMY_MARKER_BEARER", "user@example.invalid", "13812345678"] {
                XCTAssertFalse(meta.contains(secret), "\(label) leaked \(secret): \(meta)")
            }
            XCTAssertTrue(meta.contains("token=REDACTED"), "\(label) expected redacted URL token: \(meta)")
            XCTAssertTrue(meta.contains("id=4220"), "\(label) expected preserved non-secret query param: \(meta)")
            XCTAssertTrue(meta.contains("Bearer REDACTED"), "\(label) expected redacted Bearer token: \(meta)")
            XCTAssertTrue(meta.contains("[REDACTED_EMAIL]"), "\(label) expected redacted email: \(meta)")
            XCTAssertTrue(meta.contains("[REDACTED_PHONE]"), "\(label) expected redacted phone: \(meta)")
            XCTAssertTrue(meta.contains("read:4220"), "\(label) expected preserved benign domain key: \(meta)")
        }

        let uiRows = try db.fetchObservabilityEvents(sessionID: sessionId)
        XCTAssertEqual(uiRows.count, 1)
        assertRedactedMetaJSON(uiRows[0].meta_json, label: "obs_ui_events")

        let inputRows = try db.fetchObservabilityInputEvents(sessionID: sessionId)
        XCTAssertEqual(inputRows.count, 1)
        assertRedactedMetaJSON(inputRows[0].meta_json, label: "obs_input_events")
        XCTAssertEqual(inputRows[0].content_text, longEssay, "Learning contentText >512 chars must remain untouched")

        let audioRows = try db.fetchObservabilityAudioEvents(sessionID: sessionId)
        XCTAssertEqual(audioRows.count, 1)
        assertRedactedMetaJSON(audioRows[0].meta_json, label: "obs_audio_events")

        let captureRows = try db.fetchObservabilityRuns(sessionID: sessionId)
        XCTAssertEqual(captureRows.count, 1)
        XCTAssertFalse(captureRows[0].source_url.contains("DUMMY_CAPTURE_TOKEN"))
        assertRedactedMetaJSON(captureRows[0].meta_json, label: "obs_capture_runs")

        // Query obs_perf_samples meta_json directly via SQLite3.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let handle { sqlite3_close_v2(handle) } }
        var stmt: OpaquePointer?
        let perfSQL = "SELECT meta_json FROM obs_perf_samples WHERE session_id = ?;"
        XCTAssertEqual(sqlite3_prepare_v2(handle, perfSQL, -1, &stmt, nil), SQLITE_OK)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, sessionId, -1, sqliteTransient)
        var perfMetas: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 0) {
                perfMetas.append(String(cString: ptr))
            }
        }
        XCTAssertEqual(perfMetas.count, 1)
        assertRedactedMetaJSON(perfMetas.first, label: "obs_perf_samples")
    }

    func testObservabilityRecorderPerfFirstEvictionAndEagerInputFlush() async throws {
        let dbURL = tempDir.appendingPathComponent("obs_eviction_eager.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-evict", flushBatchSize: 100, flushIntervalSeconds: 60.0, maxBufferedItems: 10
        )
        for i in 0..<8 {
            recorder.recordPerfSample(kind: .memory, metricName: "m_\(i)", value: Double(i), unit: "bytes")
        }
        recorder.recordClick(controlId: "btn.save", surface: "review_panel")
        recorder.recordInputEvent(surface: "clips_editor", fieldName: "note", contentText: "important note")
        recorder.recordAudioEvent(action: .play, playSessionId: "ps-1", skill: "speaking", barSurface: "turn_bar", entityType: "speaking_session", entityId: 7)
        // Push 3 more perf samples -> cap 10 exceeded; perfSamples must be evicted FIRST!
        for i in 8..<11 {
            recorder.recordPerfSample(kind: .memory, metricName: "m_\(i)", value: Double(i), unit: "bytes")
        }
        _ = await recorder.flushNow()
        let uiEvents = try db.fetchObservabilityEvents(sessionID: "sess-evict")
        let inputEvents = try db.fetchObservabilityInputEvents(sessionID: "sess-evict")
        let audioEvents = try db.fetchObservabilityAudioEvents(sessionID: "sess-evict")
        XCTAssertEqual(uiEvents.count, 1, "UI click must survive perf-first eviction")
        XCTAssertEqual(uiEvents[0].control_id, "btn.save")
        XCTAssertEqual(uiEvents[0].surface, "review_panel")
        XCTAssertEqual(inputEvents.count, 1, "Input event must survive perf-first eviction")
        XCTAssertEqual(inputEvents[0].content_text, "important note")
        XCTAssertEqual(inputEvents[0].content_hash, ObsSanitizer.sha256Hex("important note"))
        XCTAssertEqual(audioEvents.count, 1, "Audio event must survive perf-first eviction")
        XCTAssertEqual(audioEvents[0].action, "play")

        // Verify eager flush when staged input bytes exceed 64 KB even below flushBatchSize
        let bigRecorder = ObservabilityRecorder(
            database: db, sessionId: "sess-eager", flushBatchSize: 100, flushIntervalSeconds: 60.0, maxBufferedItems: 4096
        )
        let bigChunk = String(repeating: "A", count: 24_000)
        for idx in 0..<3 {
            bigRecorder.recordInputEvent(surface: "writing", fieldName: "essay", contentText: "\(idx)-\(bigChunk)")
        }
        // Wait up to 2s for eager background flush to land without calling flushNow()
        let deadline = Date().addingTimeInterval(2.0)
        var landed = 0
        while Date() < deadline {
            landed = (try? db.fetchObservabilityInputEvents(sessionID: "sess-eager").count) ?? 0
            if landed >= 3 { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertGreaterThanOrEqual(landed, 3, "Expected >=64KB staged input events to trigger eager flush")
    }

    func testNoTTLPruneGuardsAndSpeakingAudioTakesAppendOnlyOrphanProtection() throws {
        let dbURL = tempDir.appendingPathComponent("speaking_takes_no_ttl.db")
        let db = try DatabaseManager(path: dbURL.path)

        // Seed old obs rows + speaking session/turn/drill
        _ = try db.insertObservabilityBatch(ObsBatch(
            uiEvents: [ObsUIEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:00.000Z", rawEventType: "ui_click", surface: "test", controlId: "c1")],
            inputEvents: [ObsInputEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:01.000Z", surface: "clips", fieldName: "note", contentText: "hello")],
            audioEvents: [ObsAudioEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:02.000Z", action: .play)]
        ))

        // Bare pruneObservabilityTables() and <=0 guards must NEVER delete rows
        let bare = try db.pruneObservabilityTables()
        XCTAssertEqual(bare.total_deleted, 0)
        let zeroGuarded = try db.pruneObservabilityTables(
            uiRetentionDays: 0, perfRetentionDays: 0, audioRetentionDays: 0, captureRetentionDays: 0,
            inputRetentionDays: 0, audioEventsRetentionDays: 0,
            maxUIEventsRows: 0, maxPerfSamplesRows: 0, maxAudioSpansRows: 0, maxCaptureRunsRows: 0,
            maxInputEventsRows: 0, maxAudioEventsRows: 0, sessionRetentionDays: 0
        )
        XCTAssertEqual(zeroGuarded.total_deleted, 0)
        XCTAssertEqual(try db.fetchObservabilityEvents(sessionID: "s-old").count, 1)
        XCTAssertEqual(try db.fetchObservabilityInputEvents(sessionID: "s-old").count, 1)
        XCTAssertEqual(try db.fetchObservabilityAudioEvents(sessionID: "s-old").count, 1)

        // Capture a speaking session with turn user audio -> seeds koolearn_capture take
        let capAudio = try db.attachmentStore.saveAttachment(data: Data("capture-audio-v1".utf8), kind: .audio, preferredExtension: "mp3")
        let sid = try db.saveSpeakingCapture(CapturedSpeakingDraft(
            topicTitle: "Hometown",
            partScope: "Part 1",
            practicedDate: "2026-12-13",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "q1", examinerQuestion: "Where are you from?",
                    userAudioLocalPath: capAudio, userAudioDurationSec: 12.0, userTranscript: "From Suzhou."
                ),
            ],
            captureFingerprint: "koolearn:speaking:takes-test-1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result/?id=9901"
        ))
        let turns = try db.fetchSpeakingTurns(sessionId: sid)
        XCTAssertEqual(turns.count, 1)
        let tid = turns[0].id
        let capTakes = try db.fetchSpeakingAudioTakes(speakingTurnID: tid, sourceKind: "koolearn_capture")
        XCTAssertEqual(capTakes.count, 1)
        XCTAssertEqual(capTakes[0].audio_local_path, capAudio)
        XCTAssertTrue(capTakes[0].is_active)

        // Sync spoken_retell drill and submit Take 1 then Take 2
        let synced = try db.syncReviewDrills(target: .speakingSession(sid), drills: [
            ReviewDrillDraft(
                skill: .speaking, speakingTurnId: tid, sortOrder: 1,
                payloadJSON: #"{"schema_version":1,"semantic_points_zh":["提到家乡位置"]}"#,
                explanation: "Use concrete details."
            ),
        ], strict: true)
        let drillId = synced.drills[0].id
        let take1Path = try db.attachmentStore.saveAttachment(data: Data("drill-take-1-bytes".utf8), kind: .audio, preferredExtension: "m4a")
        let take2Path = try db.attachmentStore.saveAttachment(data: Data("drill-take-2-bytes".utf8), kind: .audio, preferredExtension: "m4a")

        _ = try db.submitSpokenReviewDrillRecording(
            drillID: drillId, audioLocalPath: take1Path, audioDurationSec: 8.5,
            obsSessionId: "sess-speak", runId: "rec-1", sampleRate: 48_000, channelCount: 1
        )
        _ = try db.submitSpokenReviewDrillRecording(
            drillID: drillId, audioLocalPath: take2Path, audioDurationSec: 11.2,
            obsSessionId: "sess-speak", runId: "rec-2", sampleRate: 48_000, channelCount: 1
        )
        _ = try db.gradeReviewDrills(grades: [
            ReviewDrillGradeInput(drillId: drillId, passed: true, userTranscript: "Take two fluent answer.", agyFeedback: "Natural phrasing.")
        ])

        let drillTakes = try db.fetchSpeakingAudioTakes(reviewDrillID: drillId)
        XCTAssertEqual(drillTakes.count, 2, "Both Take 1 and Take 2 must be preserved append-only")
        XCTAssertEqual(drillTakes[0].take_index, 1)
        XCTAssertFalse(drillTakes[0].is_active)
        XCTAssertEqual(drillTakes[0].superseded_by_take_id, drillTakes[1].id)
        XCTAssertEqual(drillTakes[0].audio_local_path, take1Path)
        XCTAssertEqual(drillTakes[1].take_index, 2)
        XCTAssertTrue(drillTakes[1].is_active)
        XCTAssertNil(drillTakes[1].superseded_by_take_id)
        XCTAssertEqual(drillTakes[1].transcript, "Take two fluent answer.")
        XCTAssertEqual(drillTakes[1].agy_feedback, "Natural phrasing.")
        XCTAssertEqual(drillTakes[1].review_status, "passed")
        XCTAssertEqual(try db.fetchLatestSpeakingAudioTakeId(reviewDrillId: drillId), drillTakes[1].id)

        // Backdate both Take 1 and Take 2 files and run orphan attachment prune -> BOTH must survive!
        let oldDate = Date().addingTimeInterval(-3600)
        for rel in [take1Path, take2Path, capAudio] {
            if let url = db.attachmentStore.resolveAbsoluteURL(forRelativePath: rel) {
                try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
            }
        }
        let prunedOrphans = try db.pruneOrphanAttachments(minimumAgeSeconds: 60)
        XCTAssertEqual(prunedOrphans, 0, "Historical speaking_audio_takes must be protected from orphan pruning")
        XCTAssertNotNil(db.attachmentStore.existingFileURL(forRelativePath: take1Path))
        XCTAssertNotNil(db.attachmentStore.existingFileURL(forRelativePath: take2Path))
    }
}
