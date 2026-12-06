//
//  LogStore.swift
//  DebugCore — 2-TECH_DESIGN.md §6; PRD AC-19, AC-20, AC-21, EC-6: the Mac's persistent log
//
//  - One SQLite file (WAL), one serial queue. Writes are batched: every 100 ms or 500 rows,
//    one transaction, `INSERT OR IGNORE` so a frame seen twice `(sessionId, seq)` is stored once.
//  - The live window (last 5,000 events) lives in RAM and keeps working when the disk cannot be
//    written (EC-6): `health` turns `.failing`, the UI shows a banner, the link is untouched.
//  - Reads: keyset pages on `rowid`, full-text search (FTS5, diacritics folded) or `LIKE`.
//  - Retention runs when the store opens, then again after every `retentionEveryRows` events
//    written (no timer, so an app left running for weeks still holds the cap): sessions older
//    than 30 days, then the oldest sessions while the data is over 2 GB, down to 1.8 GB;
//    VACUUM when > 20% went.
//  - `.ttbsession` = a SQLite file with exactly one session (ATTACH + INSERT SELECT); opened
//    read-only on import with `openArchive`.
//
//  Clocks: stored timestamps are wall time from `Config.now` (ms since 1970). Sizes come from
//  `PRAGMA page_count / page_size`, never from file attributes.
//

import Foundation

final class LogStore: @unchecked Sendable {
    struct Config {
        var url: URL
        var readOnly = false
        var flushInterval: TimeInterval = 0.1
        var flushRows = 500
        var liveWindow = 5_000
        var maxAge: TimeInterval = 30 * 24 * 3600
        var maxBytes: Int64 = 2 * 1_073_741_824
        var targetBytes: Int64 = Int64(1.8 * 1_073_741_824)
        var vacuumFraction = 0.2
        /// Retention runs again after this many events were written (review LOW #7).
        var retentionEveryRows = 200_000
        /// false forces the `LIKE` search path (tests; SQLite builds without FTS5).
        var allowFTS = true
        var now: @Sendable () -> Date = { Date() }

        init(url: URL = Config.defaultURL) { self.url = url }

        static var defaultURL: URL {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return base.appendingPathComponent("TTBDebugPlus/LogStore/store.sqlite")
        }
    }

    enum Kind: String, Sendable, CaseIterable {
        case console, api, perf, deviceInfo, command, other
    }

    struct Event: Equatable, Sendable {
        var rowid: Int64?
        var sessionId: UUID
        var seq: UInt64
        var kind: Kind
        /// ms since 1970, from the device.
        var ts: Int64
        var level: String?
        var summary: String
        var url: String?
        var message: String?
        /// The record body as received (Wire JSON).
        var payload: Data
    }

    struct Session: Equatable, Sendable {
        var id: UUID
        var deviceId: UUID?
        var deviceName: String?
        var bundleId: String?
        var appVersion: String?
        /// ms since 1970 (Mac clock).
        var startedAt: Int64
        var endedAt: Int64?
        var path: String?
    }

    enum Health: Equatable, Sendable {
        case ok
        /// Disk full / read-only / I/O: live window only, nothing persisted (EC-6).
        case failing(String)
    }

    struct RetentionReport: Equatable, Sendable {
        var expiredSessions = 0
        var sizeSessions = 0
        var deletedEvents = 0
        var usedBytesBefore: Int64 = 0
        var usedBytesAfter: Int64 = 0
        var vacuumed = false
    }

    enum StoreError: Error, Equatable {
        case unavailable(String)
        case notAnArchive
        case noSuchSession
    }

    let config: Config
    let queue = DispatchQueue(label: "com.tuantruong.TTBDebugPlus.logstore")
    /// Called on `queue` whenever `health` changes.
    var onHealthChange: ((Health) -> Void)?

    private var db: SQLiteDB?
    /// Status the UI may read from any thread without waiting on `queue` (MEDIUM #3).
    /// Written on `queue` (or in init), read under `statusLock`.
    private let statusLock = NSLock()
    private var _fts = false
    private var _healthValue: Health = .ok
    private var _droppedValue = 0
    private var fts: Bool {
        get { statusLock.lock(); defer { statusLock.unlock() }; return _fts }
        set { statusLock.lock(); _fts = newValue; statusLock.unlock() }
    }
    private var _health: Health {
        get { statusLock.lock(); defer { statusLock.unlock() }; return _healthValue }
        set { statusLock.lock(); _healthValue = newValue; statusLock.unlock() }
    }
    private var _dropped: Int {
        get { statusLock.lock(); defer { statusLock.unlock() }; return _droppedValue }
        set { statusLock.lock(); _droppedValue = newValue; statusLock.unlock() }
    }
    private var pending: [Op] = []
    private var pendingEvents = 0
    private var flushScheduled = false
    private var live: [Event] = []
    private var knownSessions: Set<UUID> = []
    private var rowsSinceRetention = 0
    private var _retention: RetentionReport?
    private var insertEvent: SQLiteStatement?

    private enum Op {
        case upsertSession(Session)
        case ensureSession(UUID, deviceId: UUID?, at: Int64)
        case endSession(UUID, at: Int64)
        case event(Event)
    }

    // MARK: Open

    /// Opens (or creates) the store and runs retention. Never throws: a store that cannot be
    /// opened reports `.failing` and keeps the live window only.
    init(config: Config = Config()) {
        self.config = config
        queue.sync { openLocked() }
        // Retention can take a while on a big store: run it after init returns (MEDIUM #3).
        // `queue` is serial, so every later read or write still sees the cleaned store.
        queue.async { [self] in
            if db != nil, !config.readOnly { _retention = retentionLocked() }
        }
    }

    private init(archive: SQLiteDB, config: Config) {
        self.config = config
        db = archive
        fts = config.allowFTS && LogStoreSchema.hasFTSTable(archive)
    }

    /// Opens a `.ttbsession` read-only (import).
    static func openArchive(_ url: URL) throws -> LogStore {
        let db: SQLiteDB
        do { db = try SQLiteDB(path: url.path, readOnly: true) } catch { throw StoreError.notAnArchive }
        guard (try? db.int("PRAGMA application_id")) == LogStoreSchema.applicationId,
              (try? db.int("PRAGMA user_version")) == LogStoreSchema.version,
              (try? db.int("SELECT count(*) FROM sessions")) == 1 else { throw StoreError.notAnArchive }
        var cfg = Config(url: url)
        cfg.readOnly = true
        return LogStore(archive: db, config: cfg)
    }

    private func openLocked() {
        do {
            if !config.readOnly {
                try? FileManager.default.createDirectory(at: config.url.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
            }
            let d = try SQLiteDB(path: config.url.path, readOnly: config.readOnly)
            if config.readOnly {
                fts = config.allowFTS && LogStoreSchema.hasFTSTable(d)
            } else {
                fts = try LogStoreSchema.apply(to: d, wal: true, allowFTS: config.allowFTS)
            }
            db = d
            insertEvent = nil
            setHealth(.ok)
        } catch {
            db = nil
            setHealth(.failing("\(error)"))
        }
    }

    func close() {
        queue.sync {
            flushLocked()
            insertEvent = nil
            db?.close()
            db = nil
        }
    }

    // MARK: State

    var health: Health { _health }
    var hasFTS: Bool { fts }
    /// Events that reached the live window but could not be written.
    var droppedWrites: Int { _dropped }
    /// What retention did when the store opened (waits for it; tests and tools only).
    var lastRetention: RetentionReport? { queue.sync { _retention } }

    private func setHealth(_ h: Health) {
        guard h != _health else { return }
        _health = h
        onHealthChange?(h)
    }

    // MARK: Write

    func beginSession(_ s: Session) {
        queue.async { [self] in
            knownSessions.insert(s.id)
            enqueue(.upsertSession(s), isEvent: false)
        }
    }

    /// A device session started (`helloAck`): records it and closes the app's previous session.
    func beginSession(helloAck h: Wire.HelloAck, path: TransportPath?) {
        let now = Self.ms(config.now())
        if let prev = h.prevSessionId, prev != h.sessionId { endSession(prev, at: now) }
        beginSession(Session(id: h.sessionId, deviceId: h.deviceId, deviceName: h.deviceName,
                             bundleId: h.appInfo.bundleId, appVersion: "\(h.appInfo.version) (\(h.appInfo.build))",
                             startedAt: now, endedAt: nil, path: path.map { String(describing: $0) }))
    }

    func endSession(_ id: UUID, at ms: Int64? = nil) {
        let at = ms ?? Self.ms(config.now())
        queue.async { [self] in enqueue(.endSession(id, at: at), isEvent: false) }
    }

    /// A ring record from `SessionController.onRecord`.
    func append(_ record: DeviceLink.Record, deviceId: UUID? = nil) {
        let now = Self.ms(config.now())
        append(Self.event(from: record, nowMs: now), deviceId: deviceId)
    }

    func append(_ event: Event, deviceId: UUID? = nil) {
        let now = Self.ms(config.now())
        queue.async { [self] in
            live.append(event)
            if live.count > config.liveWindow + config.liveWindow / 2 {
                live.removeFirst(live.count - config.liveWindow)
            }
            if knownSessions.insert(event.sessionId).inserted {
                enqueue(.ensureSession(event.sessionId, deviceId: deviceId, at: now), isEvent: false)
            }
            enqueue(.event(event), isEvent: true)
        }
    }

    /// Writes everything pending now and waits.
    func flush() { queue.sync { flushLocked() } }

    private func enqueue(_ op: Op, isEvent: Bool) {
        guard !config.readOnly else { return }
        pending.append(op)
        if isEvent { pendingEvents += 1 }
        if pendingEvents >= config.flushRows {
            flushLocked()
        } else if !flushScheduled {
            flushScheduled = true
            queue.asyncAfter(deadline: .now() + config.flushInterval) { [weak self] in self?.flushLocked() }
        }
    }

    private func flushLocked() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let ops = pending
        let events = pendingEvents
        pending = []
        pendingEvents = 0
        if db == nil, !config.readOnly { openLocked() } // the disk may have room again
        guard let db else {
            _dropped += events
            forgetSessions(in: ops)
            return
        }
        do {
            try db.transaction {
                for op in ops { try write(op, db) }
            }
            setHealth(.ok)
            rowsSinceRetention += events
            if rowsSinceRetention >= config.retentionEveryRows {
                rowsSinceRetention = 0
                _retention = retentionLocked()
            }
        } catch {
            _dropped += events
            forgetSessions(in: ops)
            setHealth(.failing("\(error)"))
        }
    }

    /// A batch that was not written also lost its session rows: forget those ids so the next
    /// event of the session writes the row again (review LOW #8).
    private func forgetSessions(in ops: [Op]) {
        for op in ops {
            switch op {
            case .upsertSession(let s): knownSessions.remove(s.id)
            case .ensureSession(let id, _, _): knownSessions.remove(id)
            case .endSession, .event: break
            }
        }
    }

    private func write(_ op: Op, _ db: SQLiteDB) throws {
        switch op {
        case .upsertSession(let s):
            try db.prepare("""
            INSERT INTO sessions(id, deviceId, deviceName, bundleId, appVersion, startedAt, endedAt, path)
            VALUES (?, ?, ?, ?, ?, ?, NULL, ?)
            ON CONFLICT(id) DO UPDATE SET
                deviceId = coalesce(excluded.deviceId, deviceId),
                deviceName = coalesce(excluded.deviceName, deviceName),
                bundleId = coalesce(excluded.bundleId, bundleId),
                appVersion = coalesce(excluded.appVersion, appVersion),
                path = coalesce(excluded.path, path),
                endedAt = NULL
            """).run([.text(s.id.uuidString), (s.deviceId?.uuidString).sqlValue, s.deviceName.sqlValue,
                      s.bundleId.sqlValue, s.appVersion.sqlValue, .int(s.startedAt), s.path.sqlValue])
        case .ensureSession(let id, let deviceId, let at):
            try db.prepare("INSERT OR IGNORE INTO sessions(id, deviceId, startedAt) VALUES (?, ?, ?)")
                .run([.text(id.uuidString), (deviceId?.uuidString).sqlValue, .int(at)])
        case .endSession(let id, let at):
            try db.prepare("UPDATE sessions SET endedAt = ? WHERE id = ?").run([.int(at), .text(id.uuidString)])
        case .event(let e):
            if insertEvent == nil {
                insertEvent = try db.prepare("""
                INSERT OR IGNORE INTO events(sessionId, seq, kind, ts, level, summary, url, message, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            }
            try insertEvent?.run([.text(e.sessionId.uuidString), .int(Int64(bitPattern: e.seq)), .text(e.kind.rawValue),
                                  .int(e.ts), e.level.sqlValue, .text(e.summary), e.url.sqlValue, e.message.sqlValue,
                                  .blob(e.payload)])
        }
    }

    // MARK: Read

    /// The last `liveWindow` events, oldest first. Works even when nothing can be persisted.
    func liveWindow() -> [Event] {
        queue.sync { Array(live.suffix(config.liveWindow)) }
    }

    /// Newest first.
    func sessions() -> [Session] {
        queue.sync {
            flushLocked()
            guard let db, let s = try? db.prepare("""
            SELECT id, deviceId, deviceName, bundleId, appVersion, startedAt, endedAt, path
            FROM sessions ORDER BY startedAt DESC, rowid DESC
            """) else { return [] }
            var out: [Session] = []
            while (try? s.step()) == true {
                guard let id = s.text(0).flatMap(UUID.init(uuidString:)) else { continue }
                out.append(Session(id: id, deviceId: s.text(1).flatMap(UUID.init(uuidString:)), deviceName: s.text(2),
                                   bundleId: s.text(3), appVersion: s.text(4), startedAt: s.int(5),
                                   endedAt: s.isNull(6) ? nil : s.int(6), path: s.text(7)))
            }
            return out
        }
    }

    /// A keyset page, newest first: pass the last row's `rowid` as `before` for the next page.
    func events(sessionId: UUID? = nil, kind: Kind? = nil, before: Int64? = nil, limit: Int = 200) -> [Event] {
        var clauses: [String] = []
        var args: [SQLiteValue] = []
        if let sessionId { clauses.append("sessionId = ?"); args.append(.text(sessionId.uuidString)) }
        if let kind { clauses.append("kind = ?"); args.append(.text(kind.rawValue)) }
        if let before { clauses.append("rowid < ?"); args.append(.int(before)) }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return query("SELECT \(Self.columns) FROM events \(whereSQL) ORDER BY rowid DESC LIMIT ?", args + [.int(Int64(limit))])
    }

    /// Full-text search, newest first. FTS5 folds diacritics ("ket" finds "kết"); the `LIKE`
    /// fallback matches substrings only.
    func search(_ text: String, sessionId: UUID? = nil, before: Int64? = nil, limit: Int = 200) -> [Event] {
        var clauses: [String] = []
        var args: [SQLiteValue] = []
        let useFTS = fts
        if useFTS {
            guard let q = LogStoreSchema.ftsQuery(text) else { return [] }
            clauses.append("rowid IN (SELECT rowid FROM events_fts WHERE events_fts MATCH ?)")
            args.append(.text(q))
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return [] }
            let p = LogStoreSchema.likePattern(trimmed)
            clauses.append("(summary LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\' OR message LIKE ? ESCAPE '\\')")
            args += [.text(p), .text(p), .text(p)]
        }
        if let sessionId { clauses.append("sessionId = ?"); args.append(.text(sessionId.uuidString)) }
        if let before { clauses.append("rowid < ?"); args.append(.int(before)) }
        return query("SELECT \(Self.columns) FROM events WHERE \(clauses.joined(separator: " AND ")) ORDER BY rowid DESC LIMIT ?",
                     args + [.int(Int64(limit))])
    }

    /// API records of one session, in arrival order (HAR export).
    func apiLogs(sessionId: UUID) -> [Wire.APILog] {
        query("SELECT \(Self.columns) FROM events WHERE sessionId = ? AND kind = 'api' ORDER BY rowid ASC",
              [.text(sessionId.uuidString)])
            .compactMap { try? Wire.decode(Wire.APILog.self, from: $0.payload) }
    }

    /// HAR 1.2 of one session, read from the store (AC-21).
    func exportHAR(sessionId: UUID, creatorName: String = "DebugKit", creatorVersion: String = "3.0.0",
                   maskAuthorization: Bool = false) -> Data {
        exportHAR(sessionIds: [sessionId], creatorName: creatorName, creatorVersion: creatorVersion,
                  maskAuthorization: maskAuthorization)
    }

    /// HAR 1.2 of several sessions (one device's sessions, or every device's), entries in time order.
    func exportHAR(sessionIds: [UUID], creatorName: String = "DebugKit", creatorVersion: String = "3.0.0",
                   maskAuthorization: Bool = false) -> Data {
        let logs = sessionIds.flatMap { apiLogs(sessionId: $0) }.sorted { $0.ts < $1.ts }
        return LogStoreHAR.document(from: logs, creatorName: creatorName, creatorVersion: creatorVersion,
                                    maskAuthorization: maskAuthorization)
    }

    /// Display records of one session in arrival order (an opened `.ttbsession`, history).
    func displayRecords(sessionId: UUID, limit: Int = 50_000) -> [DisplayRecord] {
        query("SELECT \(Self.columns) FROM events WHERE sessionId = ? ORDER BY rowid ASC LIMIT ?",
              [.text(sessionId.uuidString), .int(Int64(limit))])
            .compactMap(DisplayRecord.init)
    }

    /// Bytes in use (pages minus free pages). Never a file attribute.
    func usedBytes() -> Int64 { queue.sync { usedBytesLocked() } }

    private static let columns = "rowid, sessionId, seq, kind, ts, level, summary, url, message, payload"

    private func query(_ sql: String, _ args: [SQLiteValue]) -> [Event] {
        queue.sync {
            flushLocked()
            guard let db, let s = try? db.prepare(sql), (try? s.bind(args)) != nil else { return [] }
            var out: [Event] = []
            while (try? s.step()) == true {
                guard let sid = s.text(1).flatMap(UUID.init(uuidString:)) else { continue }
                out.append(Event(rowid: s.int(0), sessionId: sid, seq: UInt64(bitPattern: s.int(2)),
                                 kind: Kind(rawValue: s.text(3) ?? "") ?? .other, ts: s.int(4), level: s.text(5),
                                 summary: s.text(6) ?? "", url: s.text(7), message: s.text(8), payload: s.blob(9)))
            }
            return out
        }
    }

    private func usedBytesLocked() -> Int64 {
        guard let db,
              let pages = try? db.int("PRAGMA page_count"),
              let free = try? db.int("PRAGMA freelist_count"),
              let size = try? db.int("PRAGMA page_size") else { return 0 }
        return (pages - free) * size
    }

    // MARK: Retention (AC-20)

    /// Runs the open-time retention again (tests; a "Clean up now" action).
    @discardableResult
    func runRetention() -> RetentionReport? {
        queue.sync {
            flushLocked()
            let r = retentionLocked()
            _retention = r
            return r
        }
    }

    private func retentionLocked() -> RetentionReport? {
        guard let db, !config.readOnly else { return nil }
        var report = RetentionReport()
        do {
            let total = try db.int("SELECT count(*) FROM events")
            let cutoff = Self.ms(config.now()) - Int64(config.maxAge * 1000)
            let expired = try ids("SELECT id FROM sessions WHERE startedAt < ? ORDER BY startedAt", [.int(cutoff)])
            report.deletedEvents += try delete(sessions: expired, db)
            report.expiredSessions = expired.count

            let used = usedBytesLocked()
            report.usedBytesBefore = used
            if used > config.maxBytes {
                // Raw row bytes understate what a session takes on disk (indexes, FTS), so this
                // picks at least enough sessions to get under the target.
                let s = try db.prepare("""
                SELECT s.id, coalesce(sum(length(e.payload) + length(e.summary)
                    + coalesce(length(e.url), 0) + coalesce(length(e.message), 0) + 64), 0)
                FROM sessions s LEFT JOIN events e ON e.sessionId = s.id
                GROUP BY s.id ORDER BY s.startedAt ASC, s.rowid ASC
                """)
                var victims: [String] = []
                var freed: Int64 = 0
                let need = used - config.targetBytes
                while freed < need, try s.step() {
                    victims.append(s.text(0) ?? "")
                    freed += s.int(1)
                }
                report.deletedEvents += try delete(sessions: victims, db)
                report.sizeSessions = victims.count
            }
            if report.deletedEvents > 0, fts {
                try? db.exec("INSERT INTO events_fts(events_fts) VALUES ('optimize')")
            }
            if total > 0, Double(report.deletedEvents) / Double(total) > config.vacuumFraction {
                try db.exec("VACUUM")
                try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
                report.vacuumed = true
            }
            report.usedBytesAfter = usedBytesLocked()
        } catch {
            setHealth(.failing("\(error)"))
        }
        return report
    }

    private func ids(_ sql: String, _ args: [SQLiteValue]) throws -> [String] {
        guard let db else { return [] }
        let s = try db.prepare(sql)
        try s.bind(args)
        var out: [String] = []
        while try s.step() { if let t = s.text(0) { out.append(t) } }
        return out
    }

    private func delete(sessions: [String], _ db: SQLiteDB) throws -> Int {
        guard !sessions.isEmpty else { return 0 }
        return try db.transaction {
            var n = 0
            let ev = try db.prepare("DELETE FROM events WHERE sessionId = ?")
            let se = try db.prepare("DELETE FROM sessions WHERE id = ?")
            for id in sessions {
                try ev.run([.text(id)])
                n += db.changes
                try se.run([.text(id)])
                knownSessions.remove(UUID(uuidString: id) ?? UUID())
            }
            return n
        }
    }

    // MARK: .ttbsession (AC-21)

    /// Writes one session to `url` as a standalone SQLite file (replaces an existing file).
    func exportSession(_ id: UUID, to url: URL) throws {
        try queue.sync {
            flushLocked()
            guard let db else { throw StoreError.unavailable("store not open") }
            guard try db.int("SELECT count(*) FROM sessions WHERE id = ?", [.text(id.uuidString)]) == 1 else {
                throw StoreError.noSuchSession
            }
            let fm = FileManager.default
            let tmp = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: tmp) }
            do {
                let out = try SQLiteDB(path: tmp.path)
                try LogStoreSchema.apply(to: out, wal: false, allowFTS: config.allowFTS)
                out.close()
            }
            try db.prepare("ATTACH DATABASE ? AS archive").run([.text(tmp.path)])
            defer { try? db.exec("DETACH DATABASE archive") }
            try db.transaction {
                try db.prepare("""
                INSERT INTO archive.sessions(id, deviceId, deviceName, bundleId, appVersion, startedAt, endedAt, path)
                SELECT id, deviceId, deviceName, bundleId, appVersion, startedAt, endedAt, path
                FROM main.sessions WHERE id = ?
                """).run([.text(id.uuidString)])
                try db.prepare("""
                INSERT INTO archive.events(sessionId, seq, kind, ts, level, summary, url, message, payload)
                SELECT sessionId, seq, kind, ts, level, summary, url, message, payload
                FROM main.events WHERE sessionId = ? ORDER BY rowid
                """).run([.text(id.uuidString)])
            }
            try db.exec("DETACH DATABASE archive")
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            try fm.moveItem(at: tmp, to: url)
        }
    }

    // MARK: Testing

    /// Makes every write fail as on a full disk (EC-6 tests); `false` restores writes.
    func simulateWriteFailure(_ on: Bool) {
        queue.sync {
            flushLocked()
            try? db?.exec("PRAGMA query_only = \(on ? 1 : 0)")
        }
    }

    // MARK: Record → event

    static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    static func event(from r: DeviceLink.Record, nowMs: Int64) -> Event {
        var e = Event(rowid: nil, sessionId: r.sessionId, seq: r.seq, kind: .other, ts: nowMs, level: nil,
                      summary: r.type.description, url: nil, message: nil, payload: r.body)
        switch r.type {
        case .consoleLog:
            e.kind = .console
            // One row per record: a batch keeps its first line's time, its most severe level,
            // and every message (so search finds any line in it).
            if let batch = Wire.ConsoleRecord.batch(from: r.body), let first = batch.first {
                let levels = Wire.ConsoleRecord.Level.allCases
                let worst = batch.map(\.level).max { levels.firstIndex(of: $0)! < levels.firstIndex(of: $1)! } ?? first.level
                e.ts = first.ts
                e.level = worst.rawValue
                e.summary = summaryLine(first.message) + (batch.count > 1 ? " (+\(batch.count - 1))" : "")
                e.message = batch.map(\.message).joined(separator: "\n")
            }
        case .apiLog:
            e.kind = .api
            if let a = try? Wire.decode(Wire.APILog.self, from: r.body) {
                e.ts = a.ts
                e.url = a.url
                e.message = a.error
                e.level = (a.error != nil || (a.status ?? 0) >= 400) ? "error" : "info"
                let result = a.status.map(String.init) ?? a.error ?? "pending"
                e.summary = summaryLine("\(a.method.uppercased()) \(a.url) \(result)")
            }
        case .perfMetrics:
            e.kind = .perf
            if let p = try? Wire.decode(Wire.PerfMetrics.self, from: r.body) {
                e.ts = p.ts
                e.summary = String(format: "CPU %.0f%% · %d MB · %d threads", p.cpu, p.memMB, p.threads)
                    + (p.fps.map { " · \($0) fps" } ?? "")
            }
        case .deviceInfo:
            e.kind = .deviceInfo
            if let d = try? Wire.decode(Wire.DeviceInfo.self, from: r.body) {
                e.summary = "\(d.model) · iOS \(d.osVersion) · \(d.locale)"
            }
        case .command, .commandResult:
            e.kind = .command
        default:
            break
        }
        return e
    }

    /// First line, at most 300 characters.
    static func summaryLine(_ s: String) -> String {
        let first = s.prefix { $0 != "\n" && $0 != "\r" }
        return first.count > 300 ? String(first.prefix(300)) + "…" : String(first)
    }
}
