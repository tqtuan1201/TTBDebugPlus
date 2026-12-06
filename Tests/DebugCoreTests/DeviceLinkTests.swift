//
//  DeviceLinkTests.swift
//  DebugCoreTests — C4: DeviceLink + DeviceLinkSupervisor against a fake device on loopback
//
//  AC-11 paused never closes · AC-12 hang · AC-13 background, then resume loses nothing ·
//  AC-14 kill → Reconnecting → Disconnected with a reason · AC-15 one state at a time from
//  LivenessEvaluator · AC-16 replayed records keep their origin session · EC-12 replay overlap
//  gives no duplicates · handshake, pairing, bad HMAC.
//

import Foundation
import XCTest
@testable import DebugCore

/// Collects what a `DeviceLinkSupervisor` emits (on its queue) for the test thread.
private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [LivenessState] = []
    private var _records: [DeviceLink.Record] = []
    private var _started: [(previous: UUID?, current: UUID, devicePrev: UUID?)] = []
    private var _paired: [(UUID, Data)] = []
    private var _closes: [DeviceLink.CloseCause] = []

    func handle(_ e: DeviceLinkSupervisor.Event) {
        lock.withLock {
            switch e {
            case .liveness(let s): _states.append(s)
            case .record(let r): _records.append(r)
            case .sessionStarted(let p, let c, let d): _started.append((p, c, d))
            case .paired(let id, let secret): _paired.append((id, secret))
            case .linkClosed(let cause): _closes.append(cause)
            case .connected, .message: break
            }
        }
    }

    var states: [LivenessState] { lock.withLock { _states } }
    var last: LivenessState? { lock.withLock { _states.last } }
    var records: [DeviceLink.Record] { lock.withLock { _records } }
    var started: [(previous: UUID?, current: UUID, devicePrev: UUID?)] { lock.withLock { _started } }
    var paired: [(UUID, Data)] { lock.withLock { _paired } }
    var closes: [DeviceLink.CloseCause] { lock.withLock { _closes } }

    func records(in session: UUID) -> [DeviceLink.Record] { records.filter { $0.sessionId == session } }
    func lastKind(is kind: LivenessState.Kind) -> Bool { last?.kind == kind }
}

final class DeviceLinkTests: XCTestCase {
    private let macId = UUID()
    private let secret = SessionCrypto.makePairingSecret()
    private var device: FakeDevice?
    private var session: DeviceLinkSupervisor?

    private var directories: [DeviceDirectory] = []

    override func tearDown() {
        session?.stop()
        session?.queue.sync {}
        directories.forEach { $0.stopAll(); $0.queue.sync {} }
        device?.stop()
    }

    // MARK: Setup

    private func makeDevice(link: WireLink = .simulator, paired: Bool = true, autoReplyPing: Bool = true) throws -> (FakeDevice, UInt16) {
        let d = try FakeDevice(link: link, pairedMacs: paired ? [macId: secret] : [:], autoReplyPing: autoReplyPing)
        device = d
        return (d, try d.start())
    }

    private func makeSession(port: UInt16, link: WireLink = .simulator, secret: Data?,
                             reconnectWindow: TimeInterval = 30, suspendedRetry: TimeInterval = 0.3,
                             refuseDial: (() -> Bool)? = nil,
                             keepDialingAfterWindow: TimeInterval? = nil) -> (DeviceLinkSupervisor, Probe) {
        var cfg = DeviceLinkSupervisor.Config(macId: macId, macName: "Test Mac", link: link)
        cfg.backoff = [0, 0.1, 0.2]
        cfg.reconnectWindow = reconnectWindow
        cfg.keepDialingAfterWindow = keepDialingAfterWindow
        cfg.suspendedRetry = suspendedRetry
        cfg.livenessInterval = 0.1
        cfg.handshakeTimeout = 2
        var ws = WSLink.Config()
        ws.pingInterval = 0.3
        ws.connectTimeout = 1
        let lock = NSLock()
        var stored = secret
        // `refuseDial` returning true makes the dial fail outright, like usbmux refusing a
        // connect to a port nobody listens on any more (the app was killed).
        let s = DeviceLinkSupervisor(config: cfg, pairingSecret: { lock.withLock { stored } },
                              dial: { q, done in
                                  if refuseDial?() == true { return done(nil) }
                                  done(.init(transport: WSLink(loopbackPort: port, config: ws, queue: q)))
                              })
        let probe = Probe()
        s.onEvent = { e in
            if case .paired(_, let new) = e { lock.withLock { stored = new } }
            probe.handle(e)
        }
        session = s
        return (s, probe)
    }

    private func connectedPair(link: WireLink = .simulator, autoReplyPing: Bool = true, reconnectWindow: TimeInterval = 30)
        throws -> (FakeDevice, DeviceLinkSupervisor, Probe) {
        let (d, port) = try makeDevice(link: link, autoReplyPing: autoReplyPing)
        let (s, p) = makeSession(port: port, link: link, secret: secret, reconnectWindow: reconnectWindow)
        s.start()
        eventually("live", timeout: 5) { p.lastKind(is: .live) }
        return (d, s, p)
    }

    private func seqs(_ records: [DeviceLink.Record]) -> [UInt64] { records.map(\.seq) }

    // MARK: Handshake, resume, ack (AC-13)

    func testHandshakeDeliversBacklogAndAcks() throws {
        let (d, port) = try makeDevice()
        d.log(5)
        let (s, p) = makeSession(port: port, secret: secret)
        s.start()
        eventually("backlog", timeout: 5) { p.records.count == 5 }
        XCTAssertEqual(seqs(p.records), [1, 2, 3, 4, 5])
        XCTAssertEqual(p.started.count, 1)
        XCTAssertEqual(p.started.first?.current, d.currentSessionId)
        XCTAssertNil(p.started.first?.previous)
        // First connect: the Mac knows nothing of this session.
        XCTAssertEqual(d.resumes.first, Wire.Resume())
        eventually("ack 5") { d.acks.last == 5 }

        d.log(3)
        eventually("live records") { p.records.count == 8 }
        eventually("ack 8") { d.acks.last == 8 }
        XCTAssertLessThan(d.acks.count, 8, "acks are batched, not one per record")
        XCTAssertTrue(p.lastKind(is: .live))
        XCTAssertGreaterThan(d.heartbeatAcks, 0)
    }

    func testReconnectResumesWithoutLoss() throws {
        let (d, _, p) = try connectedPair()
        let sid = d.currentSessionId
        d.log(4)
        eventually("first 4") { p.records.count == 4 }

        d.configure(.init(accepting: false))
        d.kill()
        d.log(6) // written while the Mac is away
        eventually("reconnecting") { p.lastKind(is: .reconnecting) }
        d.configure(.init(accepting: true))
        eventually("all 10 after resume", timeout: 5) { p.records.count == 10 }
        eventually("live again") { p.lastKind(is: .live) }

        XCTAssertEqual(seqs(p.records), Array(1 ... 10), "no record lost or duplicated")
        XCTAssertTrue(p.records.allSatisfy { $0.sessionId == sid && !$0.isReplay })
        XCTAssertEqual(d.resumes.last, Wire.Resume(lastSeqReceived: 4, prev: nil, sessionId: sid))
        XCTAssertEqual(p.started.count, 1, "same device session: no sessionStarted on reconnect")
    }

    // MARK: Liveness (AC-11 / AC-12)

    func testPausedWhenBothSignalsStopAndConnectionStaysOpen() throws {
        let (d, _, p) = try connectedPair(autoReplyPing: false)
        let connections = d.connections
        d.configure(.init(heartbeats: false))
        eventually("paused", timeout: 6) { p.lastKind(is: .paused) }
        XCTAssertEqual(d.connections, connections, "paused never re-dials")
        XCTAssertEqual(d.liveCount, 1, "paused never closes the link")
        XCTAssertFalse(p.states.contains { $0.kind == .reconnecting })

        d.configure(.init(heartbeats: true))
        eventually("live after breakpoint") { p.lastKind(is: .live) }
        XCTAssertEqual(d.connections, connections)
    }

    func testHangThenLive() throws {
        let (d, _, p) = try connectedPair()
        d.configure(.init(mainLagMs: 2000))
        eventually("hang") { p.last == .hang(lagMs: 2000) }
        d.configure(.init(mainLagMs: 0))
        eventually("live") { p.lastKind(is: .live) }
    }

    func testBackgroundFromAppStateAndSuspendedBye() throws {
        let (d, _, p) = try connectedPair()
        d.setAppState(.background)
        eventually("background") { p.lastKind(is: .background) }
        d.setAppState(.active)
        eventually("live") { p.lastKind(is: .live) }

        // Suspended: the app closes the link on purpose; the Mac keeps retrying quietly.
        d.configure(.init(accepting: false))
        let mark = p.states.count
        d.bye(.suspended)
        eventually("background after bye") { p.lastKind(is: .background) }
        Thread.sleep(forTimeInterval: 1.0) // several suspendedRetry rounds
        XCTAssertTrue(p.lastKind(is: .background))
        XCTAssertFalse(p.states.dropFirst(mark).contains { $0.kind == .reconnecting || $0.kind == .disconnected },
                       "a suspended app is Background, never Reconnecting")
        d.configure(.init(accepting: true))
        eventually("live after foreground", timeout: 3) { p.lastKind(is: .live) }
    }

    /// F2 #7: the count runs from when the app went to the background, not from its bye.
    func testSuspendedByeKeepsTheBackgroundStart() throws {
        let (d, _, p) = try connectedPair()
        d.setAppState(.background)
        eventually("background") { p.lastKind(is: .background) }
        guard case .background(let since?) = p.last else { return XCTFail("no background stamp") }
        Thread.sleep(forTimeInterval: 0.3)
        d.configure(.init(accepting: false))
        d.bye(.suspended)
        eventually("link closed, still background") { d.liveCount == 0 && p.lastKind(is: .background) }
        guard case .background(let after?) = p.last else { return XCTFail("no background stamp after bye") }
        XCTAssertEqual(after, since, accuracy: 1e-6, "bye{suspended} must not restart the count")
    }

    func testSuspendedAppOutlivesTheReconnectWindowWhenDialsAreRefused() throws {
        // USB in the background: the listener is closed, usbmux refuses every dial. The Mac
        // must keep re-dialling past `reconnectWindow` and go Live when the app is back.
        let (d, port) = try makeDevice()
        let refuse = NSLock(); var refusing = false
        let (s, p) = makeSession(port: port, secret: secret, reconnectWindow: 0.5,
                                 refuseDial: { refuse.withLock { refusing } })
        s.start()
        eventually("live", timeout: 5) { p.lastKind(is: .live) }
        refuse.withLock { refusing = true }
        let mark = p.states.count
        d.bye(.suspended)
        eventually("background after bye") { p.lastKind(is: .background) }
        Thread.sleep(forTimeInterval: 1.5) // three reconnect windows of refused dials
        XCTAssertTrue(p.lastKind(is: .background))
        XCTAssertFalse(p.states.dropFirst(mark).contains { $0.kind == .reconnecting || $0.kind == .disconnected },
                       "refused dials while suspended are not an outage")
        refuse.withLock { refusing = false }
        eventually("live after foreground", timeout: 3) { p.lastKind(is: .live) }
    }

    // MARK: Give up with a reason (AC-14)

    func testKilledAppEndsDisconnectedAfterWindow() throws {
        let (d, _, p) = try connectedPair(reconnectWindow: 1.0)
        d.configure(.init(accepting: false))
        d.kill()
        eventually("reconnecting") { p.lastKind(is: .reconnecting) }
        eventually("disconnected", timeout: 4) { p.lastKind(is: .disconnected) }
        guard case .disconnected(let reason) = p.last else { return XCTFail("not disconnected") }
        XCTAssertEqual(reason, .appExited, "failed re-dials must not overwrite the reason of the drop")

        // Gave up: no more dialling even when the app is back.
        d.configure(.init(accepting: true))
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(d.liveCount, 0)
        XCTAssertTrue(p.lastKind(is: .disconnected))
    }

    /// F1 soak: after a kill, usbmux refuses every re-dial; the reason shown at the end must
    /// still be the drop's ("App exited"), not "No response" from the failed dials.
    func testRefusedRedialsKeepTheReasonOfTheDrop() throws {
        let (d, port) = try makeDevice()
        let refuse = NSLock(); var refusing = false
        let (s, p) = makeSession(port: port, secret: secret, reconnectWindow: 1.0,
                                 refuseDial: { refuse.withLock { refusing } })
        s.start()
        eventually("live", timeout: 5) { p.lastKind(is: .live) }
        refuse.withLock { refusing = true }
        d.kill()
        eventually("reconnecting") { p.lastKind(is: .reconnecting) }
        eventually("disconnected", timeout: 4) { p.lastKind(is: .disconnected) }
        guard case .disconnected(let reason) = p.last else { return XCTFail("not disconnected") }
        XCTAssertEqual(reason, .appExited)
    }

    /// F1 soak: a killed app dropped as "No response" (a re-dial reached a half-open tunnel
    /// and the handshake timed out); the refused dials that followed prove the app is gone.
    func testRefusedDialsAfterASilentDropMeanTheAppExited() throws {
        let (d, port) = try makeDevice()
        let refuse = NSLock(); var refusing = false
        let (s, p) = makeSession(port: port, secret: secret, reconnectWindow: 6,
                                 refuseDial: { refuse.withLock { refusing } })
        s.start()
        eventually("live", timeout: 5) { p.lastKind(is: .live) }
        d.configure(.init(silent: true))
        d.kill()
        eventually("reconnecting") { p.lastKind(is: .reconnecting) }
        Thread.sleep(forTimeInterval: 2.5) // the re-dial connects, the handshake times out
        refuse.withLock { refusing = true }
        eventually("disconnected", timeout: 8) { p.lastKind(is: .disconnected) }
        XCTAssertEqual(p.last, .disconnected(.appExited))
    }

    /// F1 soak: the app relaunched 4 s before the window ended and was never found — a USB
    /// relaunch raises no usbmux event. With `keepDialingAfterWindow` the supervisor shows
    /// Disconnected but keeps dialling, and the new session goes Live on its own.
    func testKeepsDialingPastTheWindowAndFindsTheRelaunchedApp() throws {
        let (d, port) = try makeDevice()
        let refuse = NSLock(); var refusing = false
        let (s, p) = makeSession(port: port, secret: secret, reconnectWindow: 0.5,
                                 refuseDial: { refuse.withLock { refusing } }, keepDialingAfterWindow: 0.2)
        s.start()
        eventually("live", timeout: 5) { p.lastKind(is: .live) }
        let s1 = d.currentSessionId
        refuse.withLock { refusing = true }
        d.kill()
        eventually("disconnected", timeout: 3) { p.lastKind(is: .disconnected) }
        XCTAssertEqual(p.last, .disconnected(.appExited))
        s.queue.sync { XCTAssertFalse(s.isFinished, "still dialling") }
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(p.lastKind(is: .disconnected), "refused dials past the window stay quiet")

        d.restart()
        d.log(2)
        refuse.withLock { refusing = false }
        eventually("live in the new session", timeout: 3) { p.lastKind(is: .live) }
        XCTAssertNotEqual(d.currentSessionId, s1)
        eventually("new session's records") { p.records(in: d.currentSessionId).count == 2 }
    }

    func testStoppedByeIsFinal() throws {
        let (d, _, p) = try connectedPair()
        let connections = d.connections
        d.bye(.stopped)
        eventually("disconnected(stopped)") { p.last == .disconnected(.stopped) }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(d.connections, connections, "a fatal bye stops re-dialling")
    }

    // MARK: App restart: replay keeps the origin session (AC-16, EC-12)

    func testRestartReplaysMissedPrevRecordsWithOriginSession() throws {
        let (d, _, p) = try connectedPair()
        let s1 = d.currentSessionId
        d.log(5)
        eventually("first 5") { p.records.count == 5 }

        d.configure(.init(accepting: false))
        d.kill()
        d.log(3) // s1 seq 6…8, never seen by the Mac
        d.restart()
        let s2 = d.currentSessionId
        d.log(2)
        d.configure(.init(accepting: true))

        eventually("replay + new session", timeout: 5) { p.records(in: s2).count == 2 && p.records(in: s1).count == 8 }
        let replayed = p.records(in: s1).filter(\.isReplay)
        XCTAssertEqual(seqs(replayed), [6, 7, 8], "replayed records keep their origin seq")
        XCTAssertEqual(seqs(p.records(in: s1)), Array(1 ... 8))
        XCTAssertEqual(seqs(p.records(in: s2)), [1, 2])
        XCTAssertTrue(p.records(in: s2).allSatisfy { !$0.isReplay })

        XCTAssertEqual(p.started.count, 2)
        XCTAssertEqual(p.started.last?.previous, s1)
        XCTAssertEqual(p.started.last?.current, s2)
        XCTAssertEqual(p.started.last?.devicePrev, s1)
        XCTAssertEqual(d.resumes.last?.prev, .init(lastSeqReceived: 5, sessionId: s1))
        XCTAssertNil(d.resumes.last?.sessionId, "the new session is unknown to the Mac")
    }

    func testOverlappingReplayIsDeduplicated() throws {
        let (d, _, p) = try connectedPair()
        let s1 = d.currentSessionId
        d.log(5)
        eventually("first 5") { p.records.count == 5 }

        d.configure(.init(accepting: false, replayAll: true))
        d.kill()
        d.restart()
        let s2 = d.currentSessionId
        d.configure(.init(accepting: true))
        eventually("live in s2", timeout: 5) { p.started.last?.current == s2 && p.lastKind(is: .live) }
        d.log(2)
        eventually("s2 records") { p.records(in: s2).count == 2 }

        XCTAssertEqual(seqs(p.records(in: s1)), [1, 2, 3, 4, 5], "replay of records already stored is dropped")
        XCTAssertTrue(p.records(in: s1).allSatisfy { !$0.isReplay })
        XCTAssertTrue(p.lastKind(is: .live), "duplicates are dropped silently, the link stays up")
    }

    // MARK: Security

    func testSingleTamperedFrameIsDroppedAndSessionStaysLive() throws {
        let (d, _, p) = try connectedPair()
        let before = p.records.count
        d.sendTampered()
        d.log(2)
        eventually("records after the forged frame") { p.records.count == before + 2 }
        XCTAssertFalse(d.byesFromMac.contains(.badHmac))
        XCTAssertTrue(p.lastKind(is: .live))
    }

    func testTamperedFramesInARowCloseWithBadHmac() throws {
        let (d, _, p) = try connectedPair()
        for _ in 0..<DeviceLink.badHmacCloseThreshold { d.sendTampered() }
        eventually("bye badHmac to device") { d.byesFromMac.contains(.badHmac) }
        eventually("disconnected(authFailed)") { p.last == .disconnected(.authFailed) }
    }

    func testInBandPairingOnSimulator() throws {
        let (d, port) = try makeDevice(link: .simulator, paired: false)
        let (s, p) = makeSession(port: port, link: .simulator, secret: nil)
        s.start()
        eventually("paired", timeout: 5) { !p.paired.isEmpty }
        let (deviceId, newSecret) = try XCTUnwrap(p.paired.first)
        XCTAssertEqual(deviceId, d.deviceId)
        XCTAssertEqual(newSecret.count, SessionCrypto.secretSize)
        XCTAssertEqual(d.secret(for: macId), newSecret, "device stored the secret the Mac generated")
        eventually("live after pairing") { p.lastKind(is: .live) }
        d.log(2)
        eventually("records after pairing") { p.records.count == 2 }
    }

    func testRejectedPairingEndsPairRequired() throws {
        let (d, port) = try makeDevice(link: .simulator, paired: false)
        d.configure(.init(rejectPairing: true))
        let (s, p) = makeSession(port: port, link: .simulator, secret: nil)
        s.start()
        eventually("disconnected(pairRequired)", timeout: 5) { p.last == .disconnected(.pairRequired) }
        XCTAssertTrue(p.paired.isEmpty)
    }

    func testUnpairedLanRequiresPairing() throws {
        let (d, port) = try makeDevice(link: .lan, paired: false)
        let (s, p) = makeSession(port: port, link: .lan, secret: nil)
        s.start()
        eventually("disconnected(pairRequired)", timeout: 5) { p.last == .disconnected(.pairRequired) }
        XCTAssertNil(d.secret(for: macId), "LAN never pairs in-band")
        XCTAssertTrue(p.paired.isEmpty)
    }

    // MARK: D2 — QR pairing on LAN / relay (AC-8, AC-27)

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var _pairedByQR: [UUID] = []
        func handle(_ e: DeviceDirectory.Event) {
            if case .pairedByQR(let id, _) = e { lock.withLock { _pairedByQR.append(id) } }
        }
        var pairedByQR: [UUID] { lock.withLock { _pairedByQR } }
    }

    private func makeDirectory(_ store: PairingStore) -> (DeviceDirectory, Events) {
        var cfg = DeviceLinkSupervisor.Config(macId: store.macId, macName: "Test Mac", link: .lan)
        cfg.backoff = [0, 0.1, 0.2]
        cfg.livenessInterval = 0.1
        cfg.handshakeTimeout = 2
        let dir = DeviceDirectory(store: store, macName: "Test Mac", template: cfg)
        let events = Events()
        dir.onEvent = { events.handle($0) }
        directories.append(dir)
        return (dir, events)
    }

    private func lanCandidate(port: UInt16, deviceId: UUID) -> DeviceDirectory.Candidate {
        var ws = WSLink.Config()
        ws.pingInterval = 0.3
        ws.connectTimeout = 1
        return .init(key: SessionController.lanKey(deviceId), path: .lan, deviceId: deviceId, alias: nil,
                     name: "Dev iPhone") { q, done in
            done(.init(transport: WSLink(loopbackPort: port, config: ws, queue: q)))
        }
    }

    /// AC-8: an unpaired device on LAN is refused with pairRequired and its row offers the QR.
    func testPairRequiredShowsQR() throws {
        let (d, port) = try makeDevice(link: .lan, paired: false)
        let store = InMemoryPairingStore(macId: macId)
        let (dir, _) = makeDirectory(store)
        dir.upsert(lanCandidate(port: port, deviceId: d.deviceId))
        eventually("pairRequired", timeout: 5) { dir.snapshot(of: d.deviceId)?.liveness == .disconnected(.pairRequired) }

        let snap = try XCTUnwrap(dir.snapshot(of: d.deviceId))
        XCTAssertFalse(snap.paired)
        let rows = DevicePickerModel.rows([snap], now: 0)
        XCTAssertEqual(rows.map(\.needsPairing), [true], "the row shows Pair with QR…")
        XCTAssertNil(DevicePickerModel.selection(current: nil, rows: rows), "a row that needs pairing is not auto-picked")
        XCTAssertNil(d.secret(for: macId), "LAN never pairs in-band")
        XCTAssertNil(store.secret(for: d.deviceId))
    }

    /// AC-27: the QR secret signs the hello but is never sent; it is stored only once the phone
    /// that scanned it answers with a verified helloAck.
    func testNeverSendsSecretOverLan() throws {
        let (d, port) = try makeDevice(link: .lan, paired: false)
        let store = InMemoryPairingStore(macId: macId)
        let (dir, events) = makeDirectory(store)
        let qr = PairingSession.start(macId: macId, macName: "Test Mac", relay: nil)
        let secret = qr.uri.secret
        dir.beginTrial(secret)
        dir.upsert(lanCandidate(port: port, deviceId: d.deviceId))

        // Not scanned yet: the phone cannot verify the hello.
        eventually("authFailed before the scan", timeout: 5) {
            dir.snapshot(of: d.deviceId)?.liveness == .disconnected(.authFailed)
        }
        XCTAssertNil(store.secret(for: d.deviceId), "nothing stored on a failed trial")

        d.scanQR(macId: macId, secret: secret)
        dir.retryTrials()
        eventually("live after the scan", timeout: 5) { dir.snapshot(of: d.deviceId)?.liveness?.kind == .live }

        XCTAssertEqual(store.secret(for: d.deviceId), secret)
        XCTAssertEqual(dir.snapshot(of: d.deviceId)?.paired, true)
        eventually("pairedByQR", timeout: 2) { events.pairedByQR == [d.deviceId] }

        let frames = d.receivedFrames
        XCTAssertFalse(frames.isEmpty)
        for f in frames {
            XCTAssertNil(f.range(of: secret), "the QR secret never goes on the wire")
            XCTAssertNotEqual(try? WireCodec.parse(f).type, .pairRequest, "no in-band pairing on LAN")
        }

        dir.endTrial()
        dir.retryTrials()
        dir.queue.sync {}
        XCTAssertEqual(events.pairedByQR.count, 1)
    }

    /// Without a QR on screen a stranger device is never signed for.
    func testNoTrialMeansUnsignedHello() throws {
        let (d, port) = try makeDevice(link: .lan, paired: false)
        let store = InMemoryPairingStore(macId: macId)
        let (dir, _) = makeDirectory(store)
        dir.beginTrial(SessionCrypto.makePairingSecret())
        dir.endTrial()
        dir.upsert(lanCandidate(port: port, deviceId: d.deviceId))
        eventually("pairRequired", timeout: 5) { dir.snapshot(of: d.deviceId)?.liveness == .disconnected(.pairRequired) }
    }
}
