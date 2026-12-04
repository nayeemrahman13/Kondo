import Foundation
import SQLite3

public struct OperationRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: Int64
    public let createdAt: Double
    public let sourcePath: String
    public let destPath: String
    public let mode: String
    public let categoryId: String
    public let appliedTags: [String]
    public let previousRawTags: [String]
    public let confidence: Double
    public let source: String
    public let status: String
    public let decisionJSON: String

    public init(
        id: Int64,
        createdAt: Double,
        sourcePath: String,
        destPath: String,
        mode: String,
        categoryId: String,
        appliedTags: [String],
        previousRawTags: [String],
        confidence: Double,
        source: String,
        status: String,
        decisionJSON: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.sourcePath = sourcePath
        self.destPath = destPath
        self.mode = mode
        self.categoryId = categoryId
        self.appliedTags = appliedTags
        self.previousRawTags = previousRawTags
        self.confidence = confidence
        self.source = source
        self.status = status
        self.decisionJSON = decisionJSON
    }
}

public enum LedgerError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case sqlFailed(String)
    case undoSourceConflict(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): "Could not open Kondo ledger: \(msg)"
        case .sqlFailed(let msg): "Ledger SQL error: \(msg)"
        case .undoSourceConflict(let path): "Cannot undo because a file already exists at \(path)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public actor Ledger {
    public let databaseURL: URL
    private nonisolated(unsafe) var db: OpaquePointer?

    public init(databaseURL: URL = KondoPaths.ledgerDatabaseURL) throws {
        self.databaseURL = databaseURL
        let dir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let handle { sqlite3_close(handle) }
            throw LedgerError.openFailed(msg)
        }
        self.db = handle
        try Self.execSQL(
            handle,
            """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS seen_files (
                path TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                recorded_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS operations (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at REAL NOT NULL,
                source_path TEXT NOT NULL,
                dest_path TEXT NOT NULL,
                mode TEXT NOT NULL,
                category_id TEXT NOT NULL,
                applied_tags_json TEXT NOT NULL,
                previous_raw_tags_json TEXT NOT NULL,
                confidence REAL NOT NULL,
                source TEXT NOT NULL,
                status TEXT NOT NULL,
                decision_json TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_operations_created_at ON operations(created_at DESC);
            """
        )
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw LedgerError.sqlFailed(msg)
        }
    }

    private func requireDB() throws -> OpaquePointer {
        guard let db else { throw LedgerError.openFailed("Database is closed") }
        return db
    }

    // MARK: - Baseline & Seen Files

    public func isBaselineInitialized() throws -> Bool {
        let db = try requireDB()
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'baseline_initialized'", -1, &stmt, nil) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            return String(cString: ptr) == "1"
        }
        return false
    }

    public func baselineFiles(_ urls: [URL]) throws {
        let db = try requireDB()
        let now = Date().timeIntervalSince1970
        for url in urls {
            try recordSeen(url: url, now: now)
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('baseline_initialized', '1')",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func isFileSeen(url: URL) throws -> Bool {
        let db = try requireDB()
        let standardized = url.standardizedFileURL.path
        let (size, mtime) = fileFingerprint(url: url)

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "SELECT size, mtime FROM seen_files WHERE path = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, standardized, -1, sqliteTransient)
        if sqlite3_step(stmt) == SQLITE_ROW {
            let savedSize = sqlite3_column_int64(stmt, 0)
            let savedMtime = sqlite3_column_double(stmt, 1)
            return savedSize == size && abs(savedMtime - mtime) < 1.0
        }
        return false
    }

    public func recordSeen(url: URL, now: Double = Date().timeIntervalSince1970) throws {
        let db = try requireDB()
        let standardized = url.standardizedFileURL.path
        let (size, mtime) = fileFingerprint(url: url)

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO seen_files (path, size, mtime, recorded_at) VALUES (?, ?, ?, ?)",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, standardized, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, size)
        sqlite3_bind_double(stmt, 3, mtime)
        sqlite3_bind_double(stmt, 4, now)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func pruneMissingSeen() throws {
        let db = try requireDB()
        var paths: [String] = []
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT path FROM seen_files", -1, &stmt, nil) == SQLITE_OK else {
                throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    paths.append(String(cString: ptr))
                }
            }
        }
        let fm = FileManager.default
        for path in paths where !fm.fileExists(atPath: path) {
            var delStmt: OpaquePointer?
            defer { sqlite3_finalize(delStmt) }
            if sqlite3_prepare_v2(db, "DELETE FROM seen_files WHERE path = ?", -1, &delStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(delStmt, 1, path, -1, sqliteTransient)
                sqlite3_step(delStmt)
            }
        }
    }

    // MARK: - Operations & Undo

    @discardableResult
    public func recordOperation(
        sourcePath: String,
        destPath: String,
        mode: String,
        categoryId: String,
        appliedTags: [String],
        previousRawTags: [String],
        confidence: Double,
        source: String,
        status: String = "applied",
        decisionJSON: String = "{}"
    ) throws -> OperationRecord {
        let db = try requireDB()
        let now = Date().timeIntervalSince1970
        let appliedJSON = encodeStringArray(appliedTags)
        let prevJSON = encodeStringArray(previousRawTags)

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO operations (
            created_at, source_path, dest_path, mode, category_id,
            applied_tags_json, previous_raw_tags_json, confidence, source, status, decision_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_double(stmt, 1, now)
        sqlite3_bind_text(stmt, 2, sourcePath, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, destPath, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, mode, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, categoryId, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 6, appliedJSON, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 7, prevJSON, -1, sqliteTransient)
        sqlite3_bind_double(stmt, 8, confidence)
        sqlite3_bind_text(stmt, 9, source, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 10, status, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 11, decisionJSON, -1, sqliteTransient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        let rowId = sqlite3_last_insert_rowid(db)
        return OperationRecord(
            id: rowId,
            createdAt: now,
            sourcePath: sourcePath,
            destPath: destPath,
            mode: mode,
            categoryId: categoryId,
            appliedTags: appliedTags,
            previousRawTags: previousRawTags,
            confidence: confidence,
            source: source,
            status: status,
            decisionJSON: decisionJSON
        )
    }

    public func listOperations(limit: Int = 50, includeUndone: Bool = true) throws -> [OperationRecord] {
        let db = try requireDB()
        let sql = includeUndone
            ? "SELECT id, created_at, source_path, dest_path, mode, category_id, applied_tags_json, previous_raw_tags_json, confidence, source, status, decision_json FROM operations ORDER BY id DESC LIMIT ?"
            : "SELECT id, created_at, source_path, dest_path, mode, category_id, applied_tags_json, previous_raw_tags_json, confidence, source, status, decision_json FROM operations WHERE status = 'applied' ORDER BY id DESC LIMIT ?"

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var rows: [OperationRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                OperationRecord(
                    id: sqlite3_column_int64(stmt, 0),
                    createdAt: sqlite3_column_double(stmt, 1),
                    sourcePath: columnString(stmt, 2),
                    destPath: columnString(stmt, 3),
                    mode: columnString(stmt, 4),
                    categoryId: columnString(stmt, 5),
                    appliedTags: decodeStringArray(columnString(stmt, 6)),
                    previousRawTags: decodeStringArray(columnString(stmt, 7)),
                    confidence: sqlite3_column_double(stmt, 8),
                    source: columnString(stmt, 9),
                    status: columnString(stmt, 10),
                    decisionJSON: columnString(stmt, 11)
                )
            )
        }
        return rows
    }

    public func undoLast(count: Int = 1) throws -> [OperationRecord] {
        let applied = try listOperations(limit: max(1, count), includeUndone: false)
        var undone: [OperationRecord] = []
        let fm = FileManager.default

        for op in applied {
            let destURL = URL(fileURLWithPath: op.destPath)
            let sourceURL = URL(fileURLWithPath: op.sourcePath)
            var currentURL = destURL

            if op.destPath != op.sourcePath, fm.fileExists(atPath: destURL.path) {
                if fm.fileExists(atPath: sourceURL.path) {
                    throw LedgerError.undoSourceConflict(sourceURL.path)
                }
                try fm.createDirectory(at: sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: destURL, to: sourceURL)
                currentURL = sourceURL
            }

            if fm.fileExists(atPath: currentURL.path) {
                try FinderTags.restoreRawEntries(op.previousRawTags, to: currentURL)
            }

            try markOperationStatus(id: op.id, status: "undone")
            undone.append(
                OperationRecord(
                    id: op.id,
                    createdAt: op.createdAt,
                    sourcePath: op.sourcePath,
                    destPath: op.destPath,
                    mode: op.mode,
                    categoryId: op.categoryId,
                    appliedTags: op.appliedTags,
                    previousRawTags: op.previousRawTags,
                    confidence: op.confidence,
                    source: op.source,
                    status: "undone",
                    decisionJSON: op.decisionJSON
                )
            )
        }
        return undone
    }

    public func undoOperation(id: Int64) throws -> OperationRecord? {
        let all = try listOperations(limit: 500, includeUndone: false)
        guard let op = all.first(where: { $0.id == id }) else { return nil }
        let fm = FileManager.default
        let destURL = URL(fileURLWithPath: op.destPath)
        let sourceURL = URL(fileURLWithPath: op.sourcePath)
        var currentURL = destURL

        if op.destPath != op.sourcePath, fm.fileExists(atPath: destURL.path) {
            if fm.fileExists(atPath: sourceURL.path) {
                throw LedgerError.undoSourceConflict(sourceURL.path)
            }
            try fm.createDirectory(at: sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: destURL, to: sourceURL)
            currentURL = sourceURL
        }
        if fm.fileExists(atPath: currentURL.path) {
            try FinderTags.restoreRawEntries(op.previousRawTags, to: currentURL)
        }
        try markOperationStatus(id: op.id, status: "undone")
        return op
    }

    private func markOperationStatus(id: Int64, status: String) throws {
        let db = try requireDB()
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE operations SET status = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, status, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LedgerError.sqlFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Helpers

    private func fileFingerprint(url: URL) -> (Int64, Double) {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    private func columnString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private func encodeStringArray(_ arr: [String]) -> String {
        guard let data = try? JSONEncoder().encode(arr),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    private func decodeStringArray(_ str: String) -> [String] {
        guard let data = str.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return arr
    }
}
