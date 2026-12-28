import Foundation
import IELTSData
import IELTSWeb
import SQLite3
import XCTest

struct SQLiteRowReader {
    private let statement: OpaquePointer

    fileprivate init(statement: OpaquePointer) {
        self.statement = statement
    }

    var columnCount: Int32 { sqlite3_column_count(statement) }
    func isNull(_ index: Int32) -> Bool { sqlite3_column_type(statement, index) == SQLITE_NULL }
    func string(_ index: Int32) -> String { sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" }
    func optionalString(_ index: Int32) -> String? {
        guard !isNull(index), let cStr = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: cStr)
    }
    func int64(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    func optionalInt64(_ index: Int32) -> Int64? { isNull(index) ? nil : sqlite3_column_int64(statement, index) }
    func int(_ index: Int32) -> Int { Int(sqlite3_column_int64(statement, index)) }
    func optionalInt(_ index: Int32) -> Int? { optionalInt64(index).map(Int.init) }
    func double(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
    func optionalDouble(_ index: Int32) -> Double? { isNull(index) ? nil : sqlite3_column_double(statement, index) }
}

enum IELTSTestSupport {
    static func makeTempDirectory(prefix: String = "ielts-tests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeIsolatedUserDefaults(
        prefix: String = "io.github.nanzhi84.IELTSWorkbench.tests"
    ) -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        return (defaults, suiteName)
    }

    static func executeRawSQL(
        at dbPath: String,
        sql: String,
        createIfMissing: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var handle: OpaquePointer?
        let flags = createIfMissing ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READWRITE
        let openRC = sqlite3_open_v2(dbPath, &handle, flags, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath): \(msg)", file: file, line: line)
            return
        }
        defer { sqlite3_close_v2(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if execRC != SQLITE_OK {
            let desc = errMsg.map { String(cString: $0) } ?? "rc=\(execRC)"
            sqlite3_free(errMsg)
            XCTFail("SQLite exec failed (\(sql)): \(desc)", file: file, line: line)
        }
    }

    static func querySQL<T>(
        at dbPath: String,
        sql: String,
        parameters: [String] = [],
        file: StaticString = #filePath,
        line: UInt = #line,
        mapRow: (SQLiteRowReader) -> T
    ) -> [T] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath): \(msg)", file: file, line: line)
            return []
        }
        defer { sqlite3_close_v2(db) }

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let prepared = stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            XCTFail("SQLite prepare failed (\(sql)): \(String(cString: sqlite3_errmsg(db)))", file: file, line: line)
            return []
        }
        defer { sqlite3_finalize(prepared) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, value) in parameters.enumerated() {
            let bindRC = value.withCString { sqlite3_bind_text(prepared, Int32(idx + 1), $0, -1, transient) }
            guard bindRC == SQLITE_OK else {
                XCTFail("SQLite bind failed at parameter \(idx + 1) (\(sql)): \(String(cString: sqlite3_errmsg(db)))", file: file, line: line)
                return []
            }
        }

        let reader = SQLiteRowReader(statement: prepared)
        var rows: [T] = []
        while true {
            let stepRC = sqlite3_step(prepared)
            if stepRC == SQLITE_ROW {
                rows.append(mapRow(reader))
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                XCTFail("SQLite step failed (\(sql)): \(String(cString: sqlite3_errmsg(db)))", file: file, line: line)
                return []
            }
        }
        return rows
    }

    /// Generates a valid 16-bit mono PCM silent WAV file at `url` (zero repo binary assets).
    static func writeSilentWAV(
        to url: URL,
        sampleRate: UInt32 = 8000,
        durationSeconds: Double = 0.5
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = UInt32(max(1, Int((Double(sampleRate) * durationSeconds).rounded())))
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = sampleCount * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendASCII(_ str: String) { data.append(contentsOf: str.utf8) }
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(chunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16)) // PCM subchunk size
        appendLE(UInt16(1))  // PCM format
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        appendASCII("data")
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))

        try data.write(to: url, options: .atomic)
    }

    @MainActor
    static func waitUntil(
        timeout: TimeInterval = 5.0,
        pollInterval: Duration = .milliseconds(15),
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: pollInterval, clock: .suspending)
        }
        return predicate()
    }

    static func makeTestDBAndRecorder(
        in directory: URL,
        name: String,
        sessionId: String,
        flushBatchSize: Int = 200,
        flushIntervalSeconds: TimeInterval = 60.0
    ) throws -> (db: DatabaseManager, dbURL: URL, recorder: ObservabilityRecorder) {
        let dbURL = directory.appending(component: "\(name).db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: sessionId,
            flushBatchSize: flushBatchSize,
            flushIntervalSeconds: flushIntervalSeconds
        )
        return (db, dbURL, recorder)
    }

    @MainActor
    static func makeControllerAndDB(
        in directory: URL,
        name: String,
        userDefaults: UserDefaults
    ) throws -> (controller: KoolearnWebController, db: DatabaseManager, recorder: ObservabilityRecorder, dbPath: String) {
        let dbURL = directory.appending(component: "\(name).db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db, sessionId: "test-session-\(name)")
        let controller = KoolearnWebController(userDefaults: userDefaults)
        controller.observabilityRecorder = recorder
        return (controller, db, recorder, dbURL.path)
    }

    static func decodeMetaDict(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }
}

extension XCTestCase {
    func makeTempDirectory(prefix: String = "ielts-tests") throws -> URL {
        let dir = try IELTSTestSupport.makeTempDirectory(prefix: prefix)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func makeIsolatedUserDefaults(
        prefix: String = "io.github.nanzhi84.IELTSWorkbench.tests"
    ) -> UserDefaults {
        let (defaults, suiteName) = IELTSTestSupport.makeIsolatedUserDefaults(prefix: prefix)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}
