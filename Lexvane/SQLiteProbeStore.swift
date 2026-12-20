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
    var retired = false

    private func withConnection<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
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
        defer { sqlite3_close(database) }
        try check(result, expected: SQLITE_OK, database: database)
        return try body(database)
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

    func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withConnection { database in
            // Closing the connection rolls back a failed migration or write.
            try execute(database, sql: "BEGIN IMMEDIATE")
            let version = try withStatement(database, sql: "PRAGMA user_version") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_ROW, database: database)
                return sqlite3_column_int64(statement, 0)
            }
            switch version {
            case 0:
                try execute(database, sql: schema)
                try execute(database, sql: "PRAGMA user_version = 1")
            case 1:
                break
            default:
                throw Failure.unsupportedSchema(version)
            }
            let value = try body(database)
            try execute(database, sql: "COMMIT")
            return value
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
