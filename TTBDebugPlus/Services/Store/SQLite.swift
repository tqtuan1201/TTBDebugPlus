//
//  SQLite.swift
//  DebugCore — 2-TECH_DESIGN.md §6: a thin wrapper over the system libsqlite3 (no third-party code)
//
//  One connection, used from one queue at a time (the owner's serial queue). Not thread-safe.
//

import Foundation
import SQLite3

struct SQLiteError: Error, Equatable, CustomStringConvertible {
    var code: Int32
    var message: String

    var description: String { "SQLite \(code): \(message)" }

    /// Disk full / I/O / read-only: the store cannot write (EC-6).
    var isWriteFailure: Bool {
        let primary = code & 0xFF
        return primary == SQLITE_FULL || primary == SQLITE_IOERR || primary == SQLITE_READONLY
            || primary == SQLITE_CANTOPEN || primary == SQLITE_PERM
    }
}

final class SQLiteDB {
    private(set) var handle: OpaquePointer?
    let path: String

    /// `readOnly` opens an existing file without creating it.
    init(path: String, readOnly: Bool = false) throws {
        self.path = path
        let flags = readOnly
            ? SQLITE_OPEN_READONLY
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(db)
            throw SQLiteError(code: rc, message: message)
        }
        handle = db
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, 2000)
        // MEDIUM #4: defensive settings on every connection. A `.ttbsession` comes from
        // someone else, so its schema (views, triggers, defaults) is never trusted, page
        // sizes are checked as they are read, and a read-only file cannot be written even
        // by a statement that slips through. (`sqlite3_db_config` is variadic, so these
        // are the PRAGMA forms.)
        var pragmas = [
            "PRAGMA trusted_schema = OFF",
            "PRAGMA cell_size_check = ON",
            "PRAGMA foreign_keys = ON",
        ]
        if readOnly { pragmas.append("PRAGMA query_only = ON") }
        for p in pragmas { sqlite3_exec(db, p, nil, nil, nil) }
        // Caps on what one value or statement may hold (a crafted file cannot ask for more).
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 64 * 1024 * 1024)
        sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 1024 * 1024)
    }

    deinit { close() }

    func close() {
        guard let h = handle else { return }
        sqlite3_close_v2(h)
        handle = nil
    }

    var lastError: SQLiteError {
        guard let h = handle else { return SQLiteError(code: SQLITE_MISUSE, message: "closed") }
        return SQLiteError(code: sqlite3_extended_errcode(h), message: String(cString: sqlite3_errmsg(h)))
    }

    /// Runs one or more statements with no bindings.
    func exec(_ sql: String) throws {
        guard let h = handle else { throw lastError }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(h, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(err)
            throw SQLiteError(code: sqlite3_extended_errcode(h), message: message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let h = handle else { throw lastError }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw lastError }
        return SQLiteStatement(db: self, stmt: stmt)
    }

    /// Runs `body` in `BEGIN IMMEDIATE … COMMIT`; rolls back on any throw.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let out = try body()
            try exec("COMMIT")
            return out
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// First column of the first row as an integer (pragmas, counts).
    func int(_ sql: String, _ args: [SQLiteValue] = []) throws -> Int64 {
        let s = try prepare(sql)
        try s.bind(args)
        guard try s.step() else { return 0 }
        return s.int(0)
    }

    var changes: Int { handle.map { Int(sqlite3_changes($0)) } ?? 0 }

    static var hasFTS5: Bool { sqlite3_compileoption_used("ENABLE_FTS5") == 1 }
}

enum SQLiteValue: Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

extension Optional where Wrapped == String {
    var sqlValue: SQLiteValue { map(SQLiteValue.text) ?? .null }
}

final class SQLiteStatement {
    private let db: SQLiteDB
    private var stmt: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    fileprivate init(db: SQLiteDB, stmt: OpaquePointer) {
        self.db = db
        self.stmt = stmt
    }

    deinit { sqlite3_finalize(stmt) }

    func bind(_ values: [SQLiteValue]) throws {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch v {
            case .null: rc = sqlite3_bind_null(stmt, idx)
            case .int(let x): rc = sqlite3_bind_int64(stmt, idx, x)
            case .double(let x): rc = sqlite3_bind_double(stmt, idx, x)
            case .text(let s): rc = sqlite3_bind_text(stmt, idx, s, -1, Self.transient)
            case .blob(let d):
                rc = d.withUnsafeBytes { p in
                    sqlite3_bind_blob(stmt, idx, p.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(d.count), Self.transient)
                }
            }
            guard rc == SQLITE_OK else { throw db.lastError }
        }
    }

    /// true = a row is ready; false = done.
    @discardableResult
    func step() throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw db.lastError
        }
    }

    /// Binds, steps to completion.
    func run(_ values: [SQLiteValue] = []) throws {
        try bind(values)
        while try step() {}
    }

    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }

    func text(_ i: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: p)
    }

    func blob(_ i: Int32) -> Data {
        let n = Int(sqlite3_column_bytes(stmt, i))
        guard n > 0, let p = sqlite3_column_blob(stmt, i) else { return Data() }
        return Data(bytes: p, count: n)
    }
}
