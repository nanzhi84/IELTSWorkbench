import Darwin
import Foundation
import SQLite3

extension DatabaseManager {
    public nonisolated func performAsync<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable (DatabaseManager) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let op = BlockOperation {
                do { continuation.resume(returning: try work(self)) }
                catch { continuation.resume(throwing: error) }
            }
            switch qos {
            case .background:
                op.qualityOfService = .background
                op.queuePriority = .low
            case .utility:
                op.qualityOfService = .utility
                op.queuePriority = .normal
            default:
                op.qualityOfService = .userInitiated
                op.queuePriority = .high
            }
            Self.boundedAsyncQueue.addOperation(op)
        }
    }

    internal func openSQLiteHandle(flags: Int32, pathOverride: String? = nil) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let targetPath = pathOverride ?? databasePath
        let rc = sqlite3_open_v2(targetPath, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let extCode = handle.map { sqlite3_extended_errcode($0) } ?? rc
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            if let handle { sqlite3_close_v2(handle) }
            throw DatabaseError.openFailed(path: databasePath, message: message, extendedCode: extCode)
        }
        return opened
    }

    private func canUseImmutableReadOnlyFallback(for error: Error) -> Bool {
        guard isReadOnly, !isInMemoryDatabase,
              let dbError = error as? DatabaseError,
              let extCode = dbError.sqliteExtendedCode
        else { return false }
        let primary = extCode & 0xFF
        guard primary == SQLITE_CANTOPEN || primary == SQLITE_READONLY else { return false }
        var walStat = Darwin.stat()
        let hasNonEmptyWAL = (stat(databasePath + "-wal", &walStat) == 0 && walStat.st_size > 0)
        return !hasNonEmptyWAL
    }

    private func immutableReadOnlyURI() -> String {
        URL(fileURLWithPath: databasePath).standardizedFileURL.absoluteString + "?mode=ro&immutable=1"
    }

    internal func openReadOnlyConnection(pragmasSQL: String) throws -> SQLiteConnection {
        guard !isDatabaseClosed else {
            throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
        }
        let baseFlags = SQLITE_OPEN_READONLY | (isReadOnly ? SQLITE_OPEN_FULLMUTEX : SQLITE_OPEN_NOMUTEX)
        func openAndInit(flags: Int32, pathOverride: String? = nil) throws -> SQLiteConnection {
            let handle = try openSQLiteHandle(flags: flags, pathOverride: pathOverride)
            let conn = SQLiteConnection(handle: handle, isReadOnly: true, databasePath: databasePath, owner: self)
            do {
                try executeRaw(pragmasSQL, on: conn)
                if isReadOnly {
                    _ = try conn.queryInt64("SELECT 1 FROM sqlite_master LIMIT 1;", cacheable: false)
                }
                if isDatabaseClosed {
                    conn.close()
                    throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
                }
                return conn
            } catch {
                conn.close()
                throw error
            }
        }
        do {
            return try openAndInit(flags: baseFlags)
        } catch {
            guard canUseImmutableReadOnlyFallback(for: error) else { throw error }
            return try openAndInit(flags: baseFlags | SQLITE_OPEN_URI, pathOverride: immutableReadOnlyURI())
        }
    }

    internal func openReadOnlyMode() throws {
        if isInMemoryDatabase {
            throw DatabaseError.openFailed(path: databasePath, message: "In-memory database cannot be opened in read-only mode.")
        }
        var st = Darwin.stat()
        guard stat(databasePath, &st) == 0 else {
            let err = errno
            throw DatabaseError.openFailed(
                path: databasePath,
                message: "Database file does not exist or is unreadable (errno=\(err): \(String(cString: strerror(err))))."
            )
        }
        let conn = try openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        readPoolLock.withLock { idleReadConnections.append(conn) }
    }

    internal static func shouldDiscardConnection(for error: Error) -> Bool {
        switch error {
        case DatabaseError.openFailed:
            return true
        case DatabaseError.prepareFailed(_, _, let code), DatabaseError.executionFailed(_, _, let code):
            let primary = code & 0xFF
            return primary == SQLITE_CORRUPT || primary == SQLITE_IOERR || primary == SQLITE_SCHEMA
                || primary == SQLITE_NOTADB || primary == SQLITE_PROTOCOL
        default:
            return false
        }
    }

    internal typealias ReadPoolSlot = UnsafeSendableBox<SQLiteConnection?>

    private func tryAcquireReadSlot() -> ReadPoolSlot? {
        guard !isDatabaseClosed, !isInMemoryDatabase, readSemaphore.wait(timeout: .now()) == .success else { return nil }
        let popped: (closed: Bool, conn: SQLiteConnection?) = readPoolLock.withLock {
            if isReadPoolClosed { return (true, nil) }
            return (false, idleReadConnections.popLast())
        }
        if popped.closed {
            readSemaphore.signal()
            return nil
        }
        return ReadPoolSlot(popped.conn)
    }

    internal func acquireExtraReadSlots(maxExtra: Int) -> [ReadPoolSlot] {
        var slots: [ReadPoolSlot] = []
        slots.reserveCapacity(maxExtra)
        for _ in 0..<maxExtra {
            guard let slot = tryAcquireReadSlot() else { break }
            slots.append(slot)
        }
        return slots
    }

    public func verifyPooledReadRollbackDisposal() throws -> (connectionClosed: Bool, idleCountBefore: Int, idleCountAfter: Int) {
        let conn = try openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        let idleBefore = readPoolLock.withLock { idleReadConnections.count }
        try withPooledReadConnection(conn) { c in
            c.transactionDepth = 1
        }
        let idleAfter = readPoolLock.withLock { idleReadConnections.count }
        return (conn.isClosed, idleBefore, idleAfter)
    }

    internal func withPooledReadConnection<T>(_ conn: SQLiteConnection, _ body: (SQLiteConnection) throws -> T) throws -> T {
        var shouldDiscard = false
        defer {
            if conn.transactionDepth > 0 || (!conn.isClosed && sqlite3_get_autocommit(conn.handle) == 0) {
                do {
                    try conn.rollbackTransaction()
                } catch {
                    shouldDiscard = true
                    recordNonFatalDatabaseError(
                        code: "read_pool_rollback_failed",
                        context: "Pooled read connection rollback failed; discarding connection",
                        error: error
                    )
                }
                conn.transactionDepth = 0
                if !shouldDiscard && (conn.isClosed || sqlite3_get_autocommit(conn.handle) == 0) {
                    shouldDiscard = true
                    recordNonFatalDatabaseError(
                        code: "read_pool_autocommit_stuck",
                        message: "Pooled read connection remained outside autocommit after rollback; discarding connection"
                    )
                }
            } else if conn.isClosed {
                shouldDiscard = true
            }
            let returnedToPool: Bool
            if shouldDiscard {
                returnedToPool = false
            } else {
                returnedToPool = readPoolLock.withLock {
                    if isReadPoolClosed { return false }
                    idleReadConnections.append(conn)
                    return true
                }
            }
            if !returnedToPool { conn.close() }
        }
        do {
            return try body(conn)
        } catch {
            if Self.shouldDiscardConnection(for: error) {
                shouldDiscard = true
                ObsLog.database.error(
                    "Evicting pooled read connection after SQLite error: \(ObsSanitizer.sanitizeText(error.localizedDescription), privacy: .public)"
                )
            }
            throw error
        }
    }

    @inline(__always)
    private func runOnReadSlot<T>(_ slot: ReadPoolSlot, _ body: (SQLiteConnection) throws -> T) throws -> T {
        defer {
            slot.value = nil
            readSemaphore.signal()
        }
        let conn = try slot.value ?? openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        return try withPooledReadConnection(conn, body)
    }

    internal typealias ReadSlotBox<T> = UnsafeSendableBox<Result<T, Error>?>

    internal func dispatchReadSlot<T>(
        _ slot: ReadPoolSlot, group: DispatchGroup, _ work: @escaping @Sendable (SQLiteConnection) throws -> T
    ) -> ReadSlotBox<T> {
        let box = ReadSlotBox<T>(nil)
        group.enter()
        Self.asyncWorkQueue.async {
            defer { group.leave() }
            do { box.value = .success(try self.runOnReadSlot(slot, work)) }
            catch { box.value = .failure(error) }
        }
        return box
    }

    private func fanOutReadSlots<T>(
        _ slots: [ReadPoolSlot], group: DispatchGroup, _ work: @escaping @Sendable (Int, SQLiteConnection) throws -> T
    ) -> [ReadSlotBox<T>] {
        slots.enumerated().map { idx, slot in dispatchReadSlot(slot, group: group) { try work(idx, $0) } }
    }

    private static func unwrapReadBoxes<T>(_ boxes: [ReadSlotBox<T>]) throws -> [T]? {
        var out: [T] = []
        out.reserveCapacity(boxes.count)
        for box in boxes {
            guard let res = box.value else { return nil }
            out.append(try res.get())
        }
        return out
    }

    internal func runParallelReadSlices<T>(
        extraSlots: [ReadPoolSlot], local: () throws -> T, remote: @escaping @Sendable (Int, SQLiteConnection) throws -> T
    ) throws -> [T]? {
        let group = DispatchGroup()
        let boxes = fanOutReadSlots(extraSlots, group: group, remote)
        let first = Result { try local() }
        group.wait()
        guard let rest = try Self.unwrapReadBoxes(boxes) else { return nil }
        return [try first.get()] + rest
    }

    @inline(__always)
    internal func performRead<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        guard !isDatabaseClosed else {
            throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
        }
        if isInMemoryDatabase {
            return try writeQueue.sync {
                guard let conn = writeConn else {
                    throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
                }
                return try body(conn)
            }
        }
        readSemaphore.wait()
        let popped: (closed: Bool, conn: SQLiteConnection?) = readPoolLock.withLock {
            if isReadPoolClosed { return (true, nil) }
            return (false, idleReadConnections.popLast())
        }
        if popped.closed {
            readSemaphore.signal()
            throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
        }
        return try runOnReadSlot(ReadPoolSlot(popped.conn), body)
    }

    internal func performReadTx<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try performRead { conn in try inReadTransaction(on: conn) { try body(conn) } }
    }

    internal func performWrite<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false, _ body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try executeSerializedWrite(invalidating: domains, invalidateAttachments: invalidateAttachments) { (try body($0), true) }
    }

    internal func performWriteTx<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false, _ body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try performWrite(invalidating: domains, invalidateAttachments: invalidateAttachments) { conn in
            try inTransaction(on: conn) { try body(conn) }
        }
    }

    internal func performConditionalWrite<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false,
        _ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)
    ) throws -> T {
        try executeSerializedWrite(invalidating: domains, invalidateAttachments: invalidateAttachments, body)
    }

    internal func performObservabilityWrite<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try executeSerializedWrite(invalidating: [], invalidateAttachments: false, isObservability: true) { (try body($0), true) }
    }

    internal func performRawCaptureRetentionWrite<T>(_ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)) throws -> T {
        try executeSerializedWrite(invalidating: .rawCaptures, invalidateAttachments: false, body)
    }

    private func adjustInFlightLocked(isObservability: Bool, domains: CacheDomain, delta: Int) {
        if isObservability {
            inFlightObservabilityWrites = max(0, inFlightObservabilityWrites + delta)
        } else {
            inFlightWrites = max(0, inFlightWrites + delta)
            domainInFlight.adjust(domains, by: delta)
        }
    }

    private func executeSerializedWrite<T>(
        invalidating domains: CacheDomain, invalidateAttachments: Bool, isObservability: Bool = false,
        _ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)
    ) throws -> T {
        if isReadOnly { throw DatabaseError.readOnlyDatabase }
        return try writeQueue.sync {
            guard let conn = writeConn else { throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.") }
            if !isInMemoryDatabase {
                _ = refreshExternalDataVersionIfNeeded(onlyIfProbeOpen: true)
            }
            cacheLock.withLock {
                adjustInFlightLocked(isObservability: isObservability, domains: domains, delta: 1)
            }
            var committed = false
            var didMutate = false
            defer {
                var externalChanged = false
                if committed {
                    let hadProbeConn: Bool = versionProbeLock.withLock {
                        var syncedProbeDV: Int64?
                        var syncedFileStamp: ExternalFileStamp?
                        let probePresent = (!isInMemoryDatabase && versionCheckConn != nil)
                        if !isInMemoryDatabase, let probeConn = versionCheckConn {
                            let stampBefore = probeExternalFileStampLocked()
                            do {
                                if let probeDV = try probeConn.queryDataVersion() {
                                    syncedProbeDV = probeDV
                                    syncedFileStamp = stampBefore
                                }
                            } catch {
                                handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "Post-write data_version sync failed")
                            }
                        }
                        if let syncedProbeDV {
                            lastObservedDataVersion = syncedProbeDV
                            cachedFileStamp = syncedFileStamp
                        } else {
                            cachedFileStamp = nil
                        }
                        return probePresent
                    }
                    let writerDV: Int64?
                    do {
                        writerDV = try conn.queryDataVersion()
                    } catch {
                        writerDV = nil
                        recordNonFatalDatabaseError(
                            code: "data_version_probe_failed",
                            context: "Post-write writer PRAGMA data_version probe failed",
                            error: error
                        )
                    }
                    if let writerDV {
                        externalChanged = hasWriteConnDataVersion && writerDV != lastWriteConnDataVersion
                        lastWriteConnDataVersion = writerDV
                        hasWriteConnDataVersion = true
                    } else {
                        externalChanged = hadProbeConn
                    }
                }
                let isCommitted = committed
                let didMutateValue = didMutate
                let didExternalChange = externalChanged
                let shouldInvalidateDedup: Bool = cacheLock.withLock {
                    adjustInFlightLocked(isObservability: isObservability, domains: domains, delta: -1)
                    guard isCommitted else { return false }
                    if didExternalChange {
                        externalChangeEpoch &+= 1
                    }
                    if isObservability {
                        observabilityWriteEpoch &+= 1
                        cachedDeepDatabaseHealth = nil
                        if didExternalChange {
                            invalidateAllCacheLocked()
                            attachmentWriteEpoch &+= 1
                            return true
                        }
                    } else if didMutateValue {
                        let effectiveDomains: CacheDomain = didExternalChange ? .all : domains
                        mutationEpoch &+= 1
                        domainEpochs.bump(effectiveDomains)
                        cachedDeepDatabaseHealth = nil
                        if didExternalChange {
                            studyClipDedupResetEpoch &+= 1
                        }
                        if invalidateAttachments || didExternalChange {
                            attachmentWriteEpoch &+= 1
                            readCache.persistedCaptureRichness = [:]
                        }
                        readCache.clear(effectiveDomains)
                        return didExternalChange
                    } else if didExternalChange {
                        invalidateAllCacheLocked()
                        attachmentWriteEpoch &+= 1
                        return true
                    }
                    return false
                }
                if shouldInvalidateDedup { invalidateStudyClipDedupCacheUnlocked() }
            }
            let outcome = try body(conn)
            committed = true
            didMutate = outcome.didMutate
            return outcome.value
        }
    }

    // MARK: - Decoupled Version Probe (guarded by versionProbeLock, NEVER cacheLock)

    internal func ensureVersionProbeLocked() -> SQLiteConnection? {
        if isDatabaseClosed { return nil }
        if let existing = versionCheckConn { return existing }
        guard !isInMemoryDatabase else { return nil }
        do {
            let opened = try openReadOnlyConnection(pragmasSQL: Self.versionProbePragmasSQL)
            versionCheckConn = opened
            return opened
        } catch {
            ObsLog.database.error(
                "Failed opening version probe connection: \(ObsSanitizer.sanitizeText(error.localizedDescription), privacy: .public)"
            )
            return nil
        }
    }

    internal func handleVersionProbeErrorLocked(_ error: Error, probeConn: SQLiteConnection, label: String) {
        recordNonFatalDatabaseError(code: "version_probe_failed", context: label, error: error)
        cachedFileStamp = nil
        if Self.shouldDiscardConnection(for: error) {
            probeConn.close()
            versionCheckConn = nil
            lastObservedDataVersion = nil
        }
    }

    internal func probeExternalFileStampLocked() -> ExternalFileStamp? {
        guard !isInMemoryDatabase else { return nil }
        if walStatFd < 0 {
            let fd = open(databasePath + "-wal", O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            walStatFd = fd
        }
        var walSt = Darwin.stat()
        guard fstat(walStatFd, &walSt) == 0, walSt.st_nlink > 0 else {
            Darwin.close(walStatFd)
            walStatFd = -1
            return nil
        }
        return ExternalFileStamp(
            walIno: walSt.st_ino, walSize: walSt.st_size,
            walMtimeSec: walSt.st_mtimespec.tv_sec, walMtimeNsec: walSt.st_mtimespec.tv_nsec
        )
    }

    internal func queryVersionProbeDataVersion() -> Int64? {
        guard !isInMemoryDatabase else { return nil }
        return versionProbeLock.withLock {
            guard let probeConn = ensureVersionProbeLocked() else { return nil }
            do {
                return try probeConn.queryDataVersion()
            } catch {
                handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "Version probe PRAGMA data_version failed")
                return nil
            }
        }
    }

    internal func isExternalFileStampUnchanged() -> Bool {
        guard !isInMemoryDatabase else { return false }
        return versionProbeLock.withLock {
            guard let expected = cachedFileStamp,
                  let cur = probeExternalFileStampLocked(), cur == expected
            else { return false }
            return true
        }
    }

    @discardableResult
    internal func refreshExternalDataVersionIfNeeded(onlyIfProbeOpen: Bool = false) -> Bool {
        if isInMemoryDatabase { return false }
        let localInFlightEarly = cacheLock.withLock { inFlightWrites > 0 || inFlightObservabilityWrites > 0 }
        if localInFlightEarly { return false }

        return versionProbeLock.withLock {
            if cacheLock.withLock({ inFlightWrites > 0 || inFlightObservabilityWrites > 0 }) {
                return false
            }
            if onlyIfProbeOpen && versionCheckConn == nil {
                return false
            }
            if lastObservedDataVersion != nil, let expected = cachedFileStamp,
               let current = probeExternalFileStampLocked(), current == expected
            {
                return false
            }
            guard let probeConn = ensureVersionProbeLocked() else {
                cachedFileStamp = nil
                return cacheLock.withLock {
                    guard inFlightWrites == 0 && inFlightObservabilityWrites == 0 else { return false }
                    externalChangeEpoch &+= 1
                    invalidateAllCacheLocked()
                    return true
                }
            }
            let stampBefore = probeExternalFileStampLocked()
            let currentDV: Int64?
            do {
                currentDV = try probeConn.queryDataVersion()
            } catch {
                handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "Version probe PRAGMA data_version failed")
                return cacheLock.withLock {
                    guard inFlightWrites == 0 && inFlightObservabilityWrites == 0 else { return false }
                    externalChangeEpoch &+= 1
                    invalidateAllCacheLocked()
                    return true
                }
            }
            guard let currentDV else {
                cachedFileStamp = nil
                return cacheLock.withLock {
                    guard inFlightWrites == 0 && inFlightObservabilityWrites == 0 else { return false }
                    externalChangeEpoch &+= 1
                    invalidateAllCacheLocked()
                    return true
                }
            }
            let localStartedMidProbe = cacheLock.withLock { inFlightWrites > 0 || inFlightObservabilityWrites > 0 }
            if localStartedMidProbe { return false }

            cachedFileStamp = stampBefore
            guard let previousDV = lastObservedDataVersion else {
                lastObservedDataVersion = currentDV
                return false
            }
            guard currentDV != previousDV else { return false }
            lastObservedDataVersion = currentDV
            cacheLock.withLock {
                externalChangeEpoch &+= 1
                invalidateAllCacheLocked()
            }
            return true
        }
    }

    public func databaseChangeToken() -> String {
        if isInMemoryDatabase {
            return cacheLock.withLock { "me:\(mutationEpoch)|ext:\(externalChangeEpoch)" }
        }
        let earlyLocal: String? = cacheLock.withLock {
            (inFlightWrites > 0 || inFlightObservabilityWrites > 0)
                ? "me:\(mutationEpoch)|ext:\(externalChangeEpoch)" : nil
        }
        if let earlyLocal { return earlyLocal }

        return versionProbeLock.withLock {
            if let inFlightToken: String = cacheLock.withLock({
                (inFlightWrites > 0 || inFlightObservabilityWrites > 0)
                    ? "me:\(mutationEpoch)|ext:\(externalChangeEpoch)" : nil
            }) {
                return inFlightToken
            }
            if lastObservedDataVersion != nil, let expected = cachedFileStamp,
               let current = probeExternalFileStampLocked(), current == expected
            {
                return cacheLock.withLock { "me:\(mutationEpoch)|ext:\(externalChangeEpoch)" }
            }
            guard let probeConn = ensureVersionProbeLocked() else {
                ObsLog.error("databaseChangeToken could not acquire version probe connection.", category: "Database")
                return cacheLock.withLock { "me:\(mutationEpoch)|ext:fallback" }
            }
            do {
                let stampBefore = probeExternalFileStampLocked()
                guard let dv = try probeConn.queryDataVersion() else {
                    ObsLog.error("databaseChangeToken received nil PRAGMA data_version.", category: "Database")
                    cachedFileStamp = nil
                    return cacheLock.withLock { "me:\(mutationEpoch)|ext:fallback" }
                }
                let prev = lastObservedDataVersion
                let token: (str: String, committedProbe: Bool) = cacheLock.withLock {
                    if inFlightWrites > 0 || inFlightObservabilityWrites > 0 {
                        return ("me:\(mutationEpoch)|ext:\(externalChangeEpoch)", false)
                    }
                    if let prev, dv != prev {
                        externalChangeEpoch &+= 1
                        invalidateAllCacheLocked()
                    }
                    return ("me:\(mutationEpoch)|ext:\(externalChangeEpoch)", true)
                }
                if token.committedProbe {
                    lastObservedDataVersion = dv
                    cachedFileStamp = stampBefore
                }
                return token.str
            } catch {
                handleVersionProbeErrorLocked(error, probeConn: probeConn, label: "databaseChangeToken probe failed")
                return cacheLock.withLock { "me:\(mutationEpoch)|ext:fallback" }
            }
        }
    }

    public static func hasExternalChange(from oldToken: String, to newToken: String) -> Bool {
        guard !oldToken.isEmpty else { return false }
        func extSegment(_ token: String) -> String? {
            for part in token.split(separator: "|") where part.hasPrefix("ext:") {
                let value = String(part.dropFirst(4))
                return value == "fallback" ? nil : value
            }
            return nil
        }
        guard let oldExt = extSegment(oldToken), let newExt = extSegment(newToken) else { return true }
        return oldExt != newExt
    }

    // MARK: - Read Cache Helpers

    internal enum CacheCheck<T> {
        case hit(T)
        case miss(epochs: DomainEpochs, canCache: Bool)
    }

    @inline(__always)
    internal func inspectCache<T>(
        domains: CacheDomain, _ read: (ReadCache, UInt64) -> T
    ) -> (value: T?, epochs: DomainEpochs, dbAttachEpoch: UInt64, canCache: Bool) {
        _ = refreshExternalDataVersionIfNeeded()
        return cacheLock.withLockUnchecked {
            let blocked = domainInFlight.hasAny(in: domains)
            return (blocked ? nil : read(readCache, attachmentWriteEpoch), domainEpochs, attachmentWriteEpoch, !blocked)
        }
    }

    @inline(__always)
    internal func checkCache<T>(domains: CacheDomain, _ lookup: (ReadCache) -> T?) -> CacheCheck<T> {
        let state = inspectCache(domains: domains) { cache, _ in lookup(cache) }
        if let hit = state.value ?? nil {
            ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
            return .hit(hit)
        }
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false)
        return .miss(epochs: state.epochs, canCache: state.canCache)
    }

    @inline(__always)
    @discardableResult
    internal func commitCache(
        domains: CacheDomain, readEpochs: DomainEpochs,
        extraGuard: () -> Bool = { true }, _ store: (inout ReadCache) -> Void
    ) -> Bool {
        if refreshExternalDataVersionIfNeeded() { return false }
        return cacheLock.withLockUnchecked {
            guard !domainInFlight.hasAny(in: domains)
                && domainEpochs.matches(readEpochs, for: domains) && extraGuard() else { return false }
            store(&readCache)
            return true
        }
    }

    @inline(__always)
    internal func cachedRead<T>(
        domains: CacheDomain, lookup: (ReadCache) -> T?,
        store: (inout ReadCache, T) -> Void, load: (SQLiteConnection) throws -> T
    ) throws -> T {
        switch checkCache(domains: domains, lookup) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            let loaded = try performRead(load)
            if canCache { commitCache(domains: domains, readEpochs: readEpochs) { store(&$0, loaded) } }
            return loaded
        }
    }

    @inline(__always)
    internal func cachedOptionalRead<T>(
        domains: CacheDomain, lookup: (ReadCache) -> T?,
        store: (inout ReadCache, T) -> Void, load: (SQLiteConnection) throws -> T?
    ) throws -> T? {
        switch checkCache(domains: domains, lookup) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            let loaded = try performRead(load)
            if canCache, let loaded { commitCache(domains: domains, readEpochs: readEpochs) { store(&$0, loaded) } }
            return loaded
        }
    }

    internal static func localDayBucket(for date: Date) -> Int {
        if let ymd = DateFormatting.localYMD(for: date) { return ymd.year * 10_000 + ymd.month * 100 + ymd.day }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return (c.year ?? 1970) * 10_000 + (c.month ?? 1) * 100 + (c.day ?? 1)
    }

    // MARK: - SQLite Retry & Transaction Helpers

    internal static func isBusyOrLocked(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_BUSY || primary == SQLITE_LOCKED
    }

    internal static func sleepForBusyRetry(attempt: Int) {
        let base = busyRetryBaseMicros << UInt32(min(max(0, attempt), 6))
        usleep(base + UInt32.random(in: 0...(base / 2)))
    }

    internal static func stepWithRetry(
        _ stmt: OpaquePointer, resetOnRetry: Bool = false, owner: DatabaseManager? = nil, sql: String = ""
    ) -> Int32 {
        var attempt = 0
        while true {
            let rc = sqlite3_step(stmt)
            if isBusyOrLocked(rc) && attempt < maxBusyRetries {
                owner?.recordBusyRetry(rc: rc, attempt: attempt + 1, context: sql)
                if resetOnRetry { sqlite3_reset(stmt) }
                sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            return rc
        }
    }

    internal func inTransaction<T>(on conn: SQLiteConnection, _ body: () throws -> T) throws -> T {
        let depth = conn.transactionDepth
        let startNs: UInt64 = depth == 0 ? RuntimePerfSampler.monotonicUptimeNanoseconds() : 0
        let sp = "sp_\(depth)"
        if depth == 0 { try conn.beginImmediate() } else { try executeRaw("SAVEPOINT \(sp);", on: conn) }
        conn.transactionDepth = depth + 1
        defer {
            conn.transactionDepth = depth
            if depth == 0 && isReadyForQueryTelemetry {
                let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                if endNs > startNs {
                    ObsQueryRuntimeTracker.shared.recordTransaction(
                        durationMs: Double(endNs - startNs) / 1_000_000.0,
                        label: "write_tx",
                        slowThresholdMs: Double(Self.slowQueryThresholdNs) / 1_000_000.0
                    )
                }
            }
        }
        do {
            let value = try body()
            if depth == 0 { try conn.commitTransaction() } else { try executeRaw("RELEASE SAVEPOINT \(sp);", on: conn) }
            return value
        } catch {
            if depth == 0 {
                if !conn.isClosed && sqlite3_get_autocommit(conn.handle) == 0 {
                    do {
                        try conn.rollbackTransaction()
                    } catch let rollbackError {
                        recordNonFatalDatabaseError(
                            code: "tx_rollback_failed",
                            context: "Write transaction ROLLBACK failed",
                            error: rollbackError
                        )
                    }
                }
            } else {
                do {
                    try executeRaw("ROLLBACK TO SAVEPOINT \(sp); RELEASE SAVEPOINT \(sp);", on: conn)
                } catch let rollbackError {
                    recordNonFatalDatabaseError(
                        code: "savepoint_rollback_failed",
                        context: "Savepoint \(sp) rollback failed",
                        error: rollbackError
                    )
                }
            }
            throw error
        }
    }

    internal func inReadTransaction<T>(on conn: SQLiteConnection, _ body: () throws -> T) throws -> T {
        if conn.transactionDepth > 0 { return try body() }
        try conn.beginDeferred()
        conn.transactionDepth = 1
        defer { conn.transactionDepth = 0 }
        do {
            let value = try body()
            if sqlite3_get_autocommit(conn.handle) == 0 { try conn.commitTransaction() }
            return value
        } catch {
            if !conn.isClosed && sqlite3_get_autocommit(conn.handle) == 0 {
                do {
                    try conn.rollbackTransaction()
                } catch let rollbackError {
                    recordNonFatalDatabaseError(
                        code: "read_tx_rollback_failed",
                        context: "Read transaction ROLLBACK failed",
                        error: rollbackError
                    )
                }
            }
            throw error
        }
    }

    internal func executeRaw(_ sql: String, on conn: SQLiteConnection) throws {
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        defer {
            let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            if endNs > startNs, (endNs - startNs) >= Self.slowQueryThresholdNs {
                recordSlowQuery(elapsedMs: Double(endNs - startNs) / 1_000_000.0, sql: sql)
            }
        }
        var attempt = 0
        while true {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(conn.handle, sql, nil, nil, &errMsg)
            if rc == SQLITE_OK { return }
            let extCode = conn.lastExtendedErrorCode() != 0 ? conn.lastExtendedErrorCode() : rc
            let message = errMsg.map { String(cString: $0) } ?? conn.lastErrorMessage()
            if let errMsg { sqlite3_free(errMsg) }
            if Self.isBusyOrLocked(rc) && attempt < Self.maxBusyRetries {
                recordBusyRetry(rc: rc, attempt: attempt + 1, context: sql)
                Self.sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            throw DatabaseError.executionFailed(sql: sql, message: message, extendedCode: extCode)
        }
    }

    internal static func columnsHaveEqualBytes(_ stmt: OpaquePointer, lhs: Int32, rhs: Int32) -> Bool {
        guard let p1 = sqlite3_column_text(stmt, lhs), let p2 = sqlite3_column_text(stmt, rhs) else { return false }
        let n1 = Int(sqlite3_column_bytes(stmt, lhs))
        return n1 == Int(sqlite3_column_bytes(stmt, rhs)) && (n1 == 0 || memcmp(p1, p2, n1) == 0)
    }
}
