import Foundation
import SQLite3

/// Disposable M0 integer key/value storage, not a product data schema.
/// Each operation owns and closes its connection; no UI or shared connection state.
struct SQLiteProbeStore {
    typealias Failure = SQLiteFile.Failure
    let fileURL: URL
    private var file: SQLiteFile {
        SQLiteFile(fileURL: fileURL, schema: "CREATE TABLE probe_values (key INTEGER PRIMARY KEY, value INTEGER NOT NULL)")
    }

    func save(key: Int64, value: Int64) throws {
        try file.withDatabase { database in
            try withStatement(database, sql: "INSERT INTO probe_values (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value") { statement in
                try check(sqlite3_bind_int64(statement, 1, key), expected: SQLITE_OK, database: database)
                try check(sqlite3_bind_int64(statement, 2, value), expected: SQLITE_OK, database: database)
                try check(sqlite3_step(statement), expected: SQLITE_DONE, database: database)
            }
        }
    }

    func value(forKey key: Int64) throws -> Int64? {
        try file.withDatabase { database in
            try withStatement(database, sql: "SELECT value FROM probe_values WHERE key = ?") { statement in
                try check(sqlite3_bind_int64(statement, 1, key), expected: SQLITE_OK, database: database)
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return nil }
                try check(result, expected: SQLITE_ROW, database: database)
                return sqlite3_column_int64(statement, 0)
            }
        }
    }

    func delete(key: Int64) throws {
        try file.withDatabase { database in
            try withStatement(database, sql: "DELETE FROM probe_values WHERE key = ?") { statement in
                try check(sqlite3_bind_int64(statement, 1, key), expected: SQLITE_OK, database: database)
                try check(sqlite3_step(statement), expected: SQLITE_DONE, database: database)
            }
        }
    }

}

struct SQLiteFile {
    enum Failure: Error, Equatable {
        case sqlite(code: Int32, message: String)
        case unsupportedSchema(Int64)
    }

    let fileURL: URL
    let schema: String
    private let pageSize: Int?
    var retired = false {
        didSet { if retired { endPractice() } }
    }
    private final class Connection {
        let handle: OpaquePointer
        var insert: OpaquePointer?
        var schemaReady = false
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit {
            sqlite3_finalize(insert)
            sqlite3_close_v2(handle)
        }
    }
    private var practice: Connection?

    init(fileURL: URL, schema: String, pageSize: Int? = nil) {
        self.fileURL = fileURL
        self.schema = schema
        self.pageSize = pageSize
    }

    mutating func beginPractice() throws {
        guard practice == nil else { return }
        let connection = try openConnection()
        // Keep each answer independently durable without rewriting the rollback
        // journal on every tap. Close before the study directory is replaced.
        try execute(connection.handle, sql: "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL")
        if let pageSize {
            // Keep the same ~4 MB automatic checkpoint interval as 1,000
            // default SQLite pages when the study file uses smaller pages.
            try execute(connection.handle, sql: "PRAGMA wal_autocheckpoint=\(4_096_000 / pageSize)")
        }
        practice = connection
    }

    mutating func endPractice() { practice = nil }

    func withEventInsert(_ database: OpaquePointer, _ body: (OpaquePointer) throws -> Void) throws {
        guard let practice, practice.handle == database else {
            return try withStatement(database, sql: Self.insertSQL, body)
        }
        if practice.insert == nil {
            try check(sqlite3_prepare_v2(database, Self.insertSQL, -1, &practice.insert, nil),
                      expected: SQLITE_OK, database: database)
        }
        guard let statement = practice.insert else { throw CocoaError(.fileWriteUnknown) }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        try body(statement)
    }

    static let insertSQL = "INSERT INTO events (data, expires, boundary) VALUES (?, ?, ?)"

    private func openConnection() throws -> Connection {
        guard !retired else { throw CocoaError(.fileNoSuchFile) }
        var handle: OpaquePointer?
        var flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
        #endif
        let result = sqlite3_open_v2(fileURL.path, &handle, flags, nil)
        guard let database = handle else {
            throw Failure.sqlite(code: result, message: "SQLite did not return a connection")
        }
        let connection = Connection(database)
        try check(result, expected: SQLITE_OK, database: database)
        // Set before the first transaction. See Lexvane/study-storage-pages.adr.md
        if let pageSize { try execute(database, sql: "PRAGMA page_size=\(pageSize)") }
        return connection
    }

    private func withConnection<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let connection = try practice ?? openConnection()
        return try withExtendedLifetime(connection) {
            let database = connection.handle
            // A connection may survive multiple answers, never a transaction.
            defer {
                if sqlite3_get_autocommit(database) == 0 {
                    sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                }
            }
            return try body(database)
        }
    }

    func read<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withConnection { database in
            // A deferred transaction keeps a consistent snapshot without reserving the writer.
            try execute(database, sql: "BEGIN")
            let value = try body(database)
            try execute(database, sql: "COMMIT")
            return value
        }
    }

    func vacuum() throws {
        try withConnection { db in
            if let pageSize {
                try execute(db, sql: "PRAGMA journal_mode=DELETE; PRAGMA page_size=\(pageSize)")
            }
            try execute(db, sql: "VACUUM")
        }
    }

    func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withConnection { database in
            try execute(database, sql: "BEGIN IMMEDIATE")
            // Replacing the database always retires the practice connection.
            if practice?.schemaReady != true { try prepareSchema(database) }
            let value = try body(database)
            try execute(database, sql: "COMMIT")
            practice?.schemaReady = true
            return value
        }
    }

    private func prepareSchema(_ database: OpaquePointer) throws {
        let version = try withStatement(database, sql: "PRAGMA user_version") { statement in
            try check(sqlite3_step(statement), expected: SQLITE_ROW, database: database)
            return sqlite3_column_int64(statement, 0)
        }
        switch version {
        case 0:
            try execute(database, sql: schema)
            try execute(database, sql: "PRAGMA user_version = 1")
        case 1: break
        default: throw Failure.unsupportedSchema(version)
        }
    }

    private func execute(_ database: OpaquePointer, sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil), expected: SQLITE_OK, database: database)
    }

}

func withStatement<T>(
    _ database: OpaquePointer,
    sql: String,
    _ body: (OpaquePointer) throws -> T
) throws -> T {
    var statement: OpaquePointer?
    let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
    defer { sqlite3_finalize(statement) }
    try check(result, expected: SQLITE_OK, database: database)
    guard let statement else {
        throw SQLiteFile.Failure.sqlite(code: SQLITE_ERROR, message: "SQLite did not return a statement")
    }
    return try body(statement)
}

func check(_ code: Int32, expected: Int32, database: OpaquePointer) throws {
    guard code == expected else {
        throw SQLiteFile.Failure.sqlite(code: code, message: String(cString: sqlite3_errmsg(database)))
    }
}
