//
//  LogStoreTests.swift
//  DebugCoreTests — C6: LogStore (AC-19 persist + FTS + dedupe, AC-20 retention, AC-21 HAR +
//  .ttbsession, EC-6 write failure keeps the live window)
//

import Foundation
import XCTest
@testable import DebugCore

final class LogStoreTests: XCTestCase {
    private var dir: URL!
    private var lockedDirs: [URL] = []

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("LogStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for d in lockedDirs { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func config(_ name: String = "store.sqlite", now: Date = Date()) -> LogStore.Config {
        var c = LogStore.Config(url: dir.appendingPathComponent(name))
        c.now = { now }
        return c
    }

    private func console(_ message: String, session: UUID, seq: UInt64, level: Wire.ConsoleRecord.Level = .info,
                         replay: Bool = false) throws -> DeviceLink.Record {
        let body = try Wire.encode(Wire.ConsoleRecord(category: nil, file: nil, level: level, line: nil, message: message,
                                                      subsystem: nil, ts: 1_700_000_000_000 + Int64(seq)))
        return DeviceLink.Record(type: .consoleLog, body: body, sessionId: session, seq: seq, isReplay: replay)
    }

    private func api(_ url: String, method: String = "get", status: Int? = 200, error: String? = nil,
                     reqBody: Data? = nil, resBody: Data? = nil, session: UUID, seq: UInt64) throws -> DeviceLink.Record {
        let a = Wire.APILog(durationMs: 120, error: error, fullSize: nil, id: UUID(), method: method, reqBody: reqBody,
                            reqHeaders: ["Content-Type": "application/json", "Accept": "*/*"], resBody: resBody,
                            resHeaders: ["content-type": "text/plain"], status: status, truncated: false,
                            ts: 1_700_000_000_000, url: url)
        return DeviceLink.Record(type: .apiLog, body: try Wire.encode(a), sessionId: session, seq: seq, isReplay: false)
    }

    private func session(_ id: UUID = UUID(), startedAt: Int64, name: String = "Dev iPhone") -> LogStore.Session {
        LogStore.Session(id: id, deviceId: UUID(), deviceName: name, bundleId: "com.example.app", appVersion: "1.0 (1)",
                         startedAt: startedAt, endedAt: nil, path: "usb")
    }

    private func blob(_ size: Int, seed: UInt8) -> Data {
        Data((0 ..< size).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ Int(seed) &* 7) })
    }

    // MARK: AC-19

    func testPersistAcrossReopen() throws {
        let sid = UUID()
        var store: LogStore? = LogStore(config: config())
        store?.beginSession(session(sid, startedAt: LogStore.ms(Date()))) // a 1970 start would be expired by retention
        for i in 1 ... 3 { store?.append(try console("line \(i)", session: sid, seq: UInt64(i))) }
        store?.close()
        store = nil

        let reopened = LogStore(config: config())
        defer { reopened.close() }
        XCTAssertEqual(reopened.health, .ok)
        let sessions = reopened.sessions()
        XCTAssertEqual(sessions.map(\.id), [sid])
        XCTAssertEqual(sessions.first?.deviceName, "Dev iPhone")
        XCTAssertEqual(reopened.events(sessionId: sid).map(\.summary), ["line 3", "line 2", "line 1"])
        XCTAssertEqual(reopened.search("line").count, 3)
    }

    func testDedupeSessionSeq() throws {
        let a = UUID(), b = UUID()
        let store = LogStore(config: config())
        defer { store.close() }
        store.append(try console("hello", session: a, seq: 1))
        store.append(try console("hello", session: a, seq: 1))                // live duplicate
        store.append(try console("hello", session: a, seq: 1, replay: true))  // replayed copy (origin ids)
        store.append(try console("hello", session: b, seq: 1))                // other session, same seq
        XCTAssertEqual(store.events(sessionId: a).count, 1)
        XCTAssertEqual(store.events().count, 2)
        XCTAssertEqual(Set(store.sessions().map(\.id)), [a, b], "a record for an unknown session creates its row")
    }

    func testFTSSearch() throws {
        let store = LogStore(config: config())
        defer { store.close() }
        try XCTSkipUnless(store.hasFTS, "SQLite without FTS5: covered by testLikeFallbackSearch")
        let sid = UUID()
        store.append(try console("Thanh toán kết thúc", session: sid, seq: 1))
        store.append(try console("network error 500\nstack…", session: sid, seq: 2, level: .error))
        store.append(try api("https://api.example.com/v1/orders?page=2", session: sid, seq: 3))

        XCTAssertEqual(store.search("ket").map(\.seq), [1], "diacritics folded")
        XCTAssertEqual(store.search("KẾT thúc").map(\.seq), [1])
        XCTAssertEqual(store.search("netw err").map(\.seq), [2], "prefix tokens, all required")
        XCTAssertEqual(store.search("orders").map(\.seq), [3], "url is indexed")
        XCTAssertEqual(store.search("stack").map(\.seq), [2], "full message is indexed, not only the summary")
        XCTAssertEqual(store.search("\"quoted").count, 0, "quotes cannot break the query")
        XCTAssertEqual(store.search("   ").count, 0)
        XCTAssertEqual(store.events(sessionId: sid).first { $0.seq == 2 }?.summary, "network error 500")
    }

    func testLikeFallbackSearch() throws {
        var c = config()
        c.allowFTS = false
        let store = LogStore(config: c)
        defer { store.close() }
        XCTAssertFalse(store.hasFTS)
        let sid = UUID()
        store.append(try console("upload 100% done", session: sid, seq: 1))
        store.append(try console("upload 10 done", session: sid, seq: 2))
        XCTAssertEqual(store.search("100%").map(\.seq), [1], "% is literal")
        XCTAssertEqual(store.search("upload").count, 2)
    }

    func testKeysetPaging() throws {
        let store = LogStore(config: config())
        defer { store.close() }
        let sid = UUID()
        for i in 1 ... 25 { store.append(try console("m\(i)", session: sid, seq: UInt64(i))) }
        var seen: [UInt64] = []
        var cursor: Int64?
        var pages: [Int] = []
        repeat {
            let page = store.events(sessionId: sid, before: cursor, limit: 10)
            pages.append(page.count)
            seen += page.map(\.seq)
            cursor = page.last?.rowid
        } while pages.last == 10
        XCTAssertEqual(pages, [10, 10, 5])
        XCTAssertEqual(seen, Array((1 ... 25).reversed()))
    }

    func testBatchReachesDiskWithoutExplicitFlush() throws {
        let c = config()
        let store = LogStore(config: c)
        defer { store.close() }
        store.append(try console("one", session: UUID(), seq: 1))
        let reader = try SQLiteDB(path: c.url.path, readOnly: true)
        eventually("written within the 100 ms batch window", timeout: 1) {
            (try? reader.int("SELECT count(*) FROM events")) == 1
        }
        reader.close()
    }

    func testRecordMappingAndHelloAck() throws {
        let store = LogStore(config: config())
        defer { store.close() }
        let prev = UUID(), sid = UUID()
        store.beginSession(session(prev, startedAt: 1))
        let ack = Wire.HelloAck(appInfo: .init(build: "7", bundleId: "com.example.app", version: "2.0"), deviceId: UUID(),
                                deviceName: "Dev iPhone", isSimulator: false, model: "iPhone", needsPair: nil,
                                nonceD: Data(count: 16), osVersion: "18.0", pid: 1, prevSessionId: prev,
                                sessionId: sid, simUDID: nil)
        store.beginSession(helloAck: ack, path: .usb)
        store.append(try api("https://x.test/a", method: "post", status: 404, session: sid, seq: 1))
        store.append(try console("boom", session: sid, seq: 2, level: .fault))

        let rows = store.sessions()
        XCTAssertNotNil(rows.first { $0.id == prev }?.endedAt, "previous session closed")
        let current = try XCTUnwrap(rows.first { $0.id == sid })
        XCTAssertEqual(current.appVersion, "2.0 (7)")
        XCTAssertEqual(current.path, "usb")
        XCTAssertNil(current.endedAt)

        let events = store.events(sessionId: sid).sorted { $0.seq < $1.seq }
        XCTAssertEqual(events.map(\.kind), [.api, .console])
        XCTAssertEqual(events[0].summary, "POST https://x.test/a 404")
        XCTAssertEqual(events[0].level, "error")
        XCTAssertEqual(events[0].url, "https://x.test/a")
        XCTAssertEqual(events[1].level, "fault")
    }

    // MARK: AC-20

    func testRetention30DaysAnd2GB() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMs = LogStore.ms(now)
        let day: Int64 = 86_400_000
        let old = UUID()
        let recent = (0 ..< 8).map { _ in UUID() }
        do {
            let store = LogStore(config: config(now: now))
            store.beginSession(session(old, startedAt: nowMs - 31 * day))
            store.append(LogStore.Event(rowid: nil, sessionId: old, seq: 1, kind: .other, ts: 0, level: nil,
                                        summary: "old", url: nil, message: nil, payload: blob(4096, seed: 0)))
            for (i, id) in recent.enumerated() {
                store.beginSession(session(id, startedAt: nowMs - Int64(8 - i) * 3_600_000))
                for s in 1 ... 20 {
                    store.append(LogStore.Event(rowid: nil, sessionId: id, seq: UInt64(s), kind: .other, ts: 0, level: nil,
                                                summary: "s\(i)-\(s)", url: nil, message: nil,
                                                payload: blob(4096, seed: UInt8(i * 20 + s))))
                }
            }
            store.flush()
            XCTAssertEqual(store.lastRetention?.deletedEvents, 0, "nothing to clean on the first open")
            store.close()
        }

        // Within limits: only the 31-day-old session goes; no VACUUM for < 20%.
        do {
            let store = LogStore(config: config(now: now))
            let r = try XCTUnwrap(store.lastRetention, "retention runs when the store opens")
            XCTAssertEqual(r.expiredSessions, 1)
            XCTAssertEqual(r.sizeSessions, 0)
            XCTAssertFalse(r.vacuumed)
            XCTAssertEqual(Set(store.sessions().map(\.id)), Set(recent))
            store.close()
        }

        // Over the size cap (small thresholds stand in for 2 GB / 1.8 GB).
        var c = config(now: now)
        c.maxBytes = 300_000
        c.targetBytes = 250_000
        let store = LogStore(config: c)
        defer { store.close() }
        let r = try XCTUnwrap(store.lastRetention)
        XCTAssertGreaterThan(r.usedBytesBefore, c.maxBytes)
        XCTAssertGreaterThan(r.sizeSessions, 0)
        XCTAssertLessThanOrEqual(r.usedBytesAfter, c.targetBytes)
        XCTAssertTrue(r.vacuumed, "more than 20% deleted")
        let kept = store.sessions().map(\.id)
        XCTAssertEqual(Set(kept), Set(recent.suffix(kept.count)), "the oldest sessions go first")
        XCTAssertTrue(kept.contains(recent.last!))
        XCTAssertEqual(store.events().count, kept.count * 20)
        XCTAssertEqual(store.search("s7").count, 20, "FTS index follows the deletes")
    }

    // MARK: EC-6

    func testWriteFailureKeepsLiveWindow() throws {
        // 1. The folder cannot be written: no database at all.
        let locked = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        lockedDirs.append(locked)
        var c = LogStore.Config(url: locked.appendingPathComponent("LogStore/store.sqlite"))
        c.liveWindow = 5
        let blocked = LogStore(config: c)
        guard case .failing = blocked.health else { return XCTFail("expected failing, got \(blocked.health)") }
        let sid = UUID()
        for i in 1 ... 12 { blocked.append(try console("m\(i)", session: sid, seq: UInt64(i))) }
        blocked.flush()
        XCTAssertEqual(blocked.liveWindow().map(\.seq), Array(8 ... 12), "live window keeps the last N")
        XCTAssertEqual(blocked.droppedWrites, 12)
        XCTAssertEqual(blocked.events().count, 0)
        blocked.close()

        // 2. Writes start failing mid-run (disk full), then recover.
        let store = LogStore(config: config())
        defer { store.close() }
        let lock = NSLock()
        var changes: [LogStore.Health] = []
        store.onHealthChange = { h in lock.withLock { changes.append(h) } }
        for i in 1 ... 3 { store.append(try console("ok\(i)", session: sid, seq: UInt64(i))) }
        store.flush()
        store.simulateWriteFailure(true)
        for i in 4 ... 5 { store.append(try console("lost\(i)", session: sid, seq: UInt64(i))) }
        store.flush()
        guard case .failing = store.health else { return XCTFail("expected failing") }
        XCTAssertEqual(store.liveWindow().map(\.seq), [1, 2, 3, 4, 5], "the UI still shows every record")
        XCTAssertEqual(store.droppedWrites, 2)

        store.simulateWriteFailure(false)
        store.append(try console("back", session: sid, seq: 6))
        store.flush()
        XCTAssertEqual(store.health, .ok)
        XCTAssertEqual(store.events(sessionId: sid).map(\.seq), [6, 3, 2, 1])
        XCTAssertEqual(lock.withLock { changes.count }, 2, "failing, then ok")
    }

    // MARK: AC-21

    func testSessionArchiveRoundTrip() throws {
        let store = LogStore(config: config())
        defer { store.close() }
        let a = UUID(), b = UUID()
        store.beginSession(session(a, startedAt: 10))
        store.beginSession(session(b, startedAt: 20, name: "Other"))
        store.append(try console("kết nối lại", session: a, seq: 1))
        store.append(try api("https://api.example.com/v1/x", session: a, seq: 2))
        store.append(try console("not exported", session: b, seq: 1))

        let file = dir.appendingPathComponent("a.ttbsession")
        try store.exportSession(a, to: file)
        try store.exportSession(a, to: file) // overwrite is fine

        let archive = try LogStore.openArchive(file)
        defer { archive.close() }
        XCTAssertEqual(archive.sessions(), store.sessions().filter { $0.id == a })
        let strip: ([LogStore.Event]) -> [LogStore.Event] = { $0.map { var e = $0; e.rowid = nil; return e } }
        XCTAssertEqual(strip(archive.events()), strip(store.events(sessionId: a)))
        XCTAssertEqual(archive.search(store.hasFTS ? "ket" : "kết").map(\.seq), [1])
        XCTAssertEqual(archive.exportHAR(sessionId: a), store.exportHAR(sessionId: a))

        archive.append(try console("ignored", session: a, seq: 9))
        archive.flush()
        XCTAssertEqual(archive.events().count, 2, "read-only")

        XCTAssertThrowsError(try store.exportSession(UUID(), to: dir.appendingPathComponent("none.ttbsession"))) {
            XCTAssertEqual($0 as? LogStore.StoreError, .noSuchSession)
        }
        let junk = dir.appendingPathComponent("junk.ttbsession")
        try Data("not sqlite".utf8).write(to: junk)
        XCTAssertThrowsError(try LogStore.openArchive(junk)) { XCTAssertEqual($0 as? LogStore.StoreError, .notAnArchive) }
        XCTAssertThrowsError(try LogStore.openArchive(dir.appendingPathComponent("store.sqlite")),
                             "the full store holds two sessions, not an archive") {
            XCTAssertEqual($0 as? LogStore.StoreError, .notAnArchive)
        }
    }

    func testHARFromLogStoreMatchesExporterMapping() throws {
        let store = LogStore(config: config())
        defer { store.close() }
        let sid = UUID()
        store.append(try api("https://api.example.com/v1/orders?page=2&q=a", method: "post", status: 201,
                             reqBody: Data(#"{"a":1}"#.utf8), resBody: Data("created".utf8), session: sid, seq: 1))
        store.append(try api("https://api.example.com/bin", status: nil, error: "timed out",
                             resBody: Data([0xFF, 0xFE, 0x00]), session: sid, seq: 2))
        store.append(try console("not an api row", session: sid, seq: 3))

        let har = try JSONDecoder().decode(LogStoreHAR.Root.self, from: store.exportHAR(sessionId: sid))
        XCTAssertEqual(har.log.version, "1.2")
        XCTAssertEqual(har.log.creator.name, "DebugKit")
        XCTAssertEqual(har.log.entries.count, 2)

        let e1 = har.log.entries[0]
        XCTAssertEqual(e1.startedDateTime, "2023-11-14T22:13:20.000Z")
        XCTAssertEqual(e1.time, 120)
        XCTAssertEqual(e1.request.method, "POST")
        XCTAssertEqual(e1.request.url, "https://api.example.com/v1/orders?page=2&q=a")
        XCTAssertEqual(e1.request.queryString, [.init(name: "page", value: "2"), .init(name: "q", value: "a")])
        XCTAssertEqual(e1.request.headers.map(\.name), ["Accept", "Content-Type"])
        XCTAssertEqual(e1.request.postData, .init(mimeType: "application/json", text: #"{"a":1}"#))
        XCTAssertEqual(e1.request.headersSize, -1)
        XCTAssertEqual(e1.response.status, 201)
        XCTAssertEqual(e1.response.statusText, HTTPURLResponse.localizedString(forStatusCode: 201))
        XCTAssertEqual(e1.response.content, .init(size: 7, mimeType: "text/plain", text: "created", encoding: nil))
        XCTAssertEqual(e1.timings, .init(send: 0, wait: 120, receive: 0))

        let e2 = har.log.entries[1]
        XCTAssertNil(e2.request.postData)
        XCTAssertEqual(e2.response.status, 0)
        XCTAssertEqual(e2.response.statusText, "timed out")
        XCTAssertEqual(e2.response.content.encoding, "base64")
        XCTAssertEqual(Data(base64Encoded: e2.response.content.text), Data([0xFF, 0xFE, 0x00]))
    }

    /// MEDIUM #4: every connection is defensive; a read-only one (an imported archive) cannot write.
    func testConnectionsAreDefensive() throws {
        let path = dir.appendingPathComponent("defensive.sqlite").path
        let rw = try SQLiteDB(path: path)
        XCTAssertEqual(try rw.int("PRAGMA trusted_schema"), 0)
        XCTAssertEqual(try rw.int("PRAGMA cell_size_check"), 1)
        XCTAssertEqual(try rw.int("PRAGMA query_only"), 0)
        try rw.exec("CREATE TABLE t (x INTEGER)")
        rw.close()

        let ro = try SQLiteDB(path: path, readOnly: true)
        XCTAssertEqual(try ro.int("PRAGMA query_only"), 1)
        XCTAssertEqual(try ro.int("PRAGMA trusted_schema"), 0)
        XCTAssertThrowsError(try ro.exec("INSERT INTO t VALUES (1)"))
    }
}
