//
//  LogStoreSchema.swift
//  DebugCore — 2-TECH_DESIGN.md §6: LogStore tables, FTS5 index, version
//
//  `events.url` / `events.message` exist so the external-content FTS table can index them.
//  FTS5 is checked at run time; without it search falls back to `LIKE` (no diacritics folding).
//

import Foundation

enum LogStoreSchema {
    static let version: Int64 = 1
    /// 'TTBS' — marks both the store and `.ttbsession` archives.
    static let applicationId: Int64 = 0x5454_4253

    static let tables = """
    CREATE TABLE IF NOT EXISTS sessions(
        id TEXT PRIMARY KEY,
        deviceId TEXT,
        deviceName TEXT,
        bundleId TEXT,
        appVersion TEXT,
        startedAt INTEGER NOT NULL,
        endedAt INTEGER,
        path TEXT
    );
    CREATE TABLE IF NOT EXISTS events(
        rowid INTEGER PRIMARY KEY,
        sessionId TEXT NOT NULL,
        seq INTEGER NOT NULL,
        kind TEXT NOT NULL,
        ts INTEGER NOT NULL,
        level TEXT,
        summary TEXT NOT NULL,
        url TEXT,
        message TEXT,
        payload BLOB,
        UNIQUE(sessionId, seq)
    );
    CREATE INDEX IF NOT EXISTS events_kind ON events(sessionId, kind);
    CREATE INDEX IF NOT EXISTS sessions_started ON sessions(startedAt);
    """

    static let fts = """
    CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
        summary, url, message,
        content='events', content_rowid='rowid',
        tokenize='unicode61 remove_diacritics 2'
    );
    CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
        INSERT INTO events_fts(rowid, summary, url, message) VALUES (new.rowid, new.summary, new.url, new.message);
    END;
    CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
        INSERT INTO events_fts(events_fts, rowid, summary, url, message)
        VALUES ('delete', old.rowid, old.summary, old.url, old.message);
    END;
    """

    /// Creates or checks the schema. Returns whether FTS5 is available.
    @discardableResult
    static func apply(to db: SQLiteDB, wal: Bool, allowFTS: Bool = true) throws -> Bool {
        if wal { try db.exec("PRAGMA journal_mode = WAL") }
        try db.exec("PRAGMA synchronous = NORMAL")
        let current = try db.int("PRAGMA user_version")
        if current != 0 && current != version { throw SQLiteError(code: 1, message: "unsupported LogStore version \(current)") }
        try db.exec(tables)
        var hasFTS = false
        if allowFTS && SQLiteDB.hasFTS5 {
            hasFTS = (try? db.exec(fts)) != nil
        }
        try db.exec("PRAGMA user_version = \(version)")
        try db.exec("PRAGMA application_id = \(applicationId)")
        return hasFTS
    }

    /// Whether an existing database (archive opened read-only) has a usable FTS table.
    static func hasFTSTable(_ db: SQLiteDB) -> Bool {
        guard SQLiteDB.hasFTS5 else { return false }
        return ((try? db.int("SELECT count(*) FROM sqlite_master WHERE name = 'events_fts'")) ?? 0) > 0
    }

    /// User text → FTS5 query: every token quoted and prefix-matched, all required.
    static func ftsQuery(_ text: String) -> String? {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map { tok in
            "\"" + tok.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
        }
        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }

    /// `LIKE` pattern with `\` as the escape character.
    static func likePattern(_ text: String) -> String {
        var out = "%"
        for c in text {
            if c == "%" || c == "_" || c == "\\" { out.append("\\") }
            out.append(c)
        }
        return out + "%"
    }
}
