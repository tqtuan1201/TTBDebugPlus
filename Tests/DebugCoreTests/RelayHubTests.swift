//
//  RelayHubTests.swift
//  DebugCoreTests — C7: PROTOCOL §8 relay (RelayHub + SessionController.relayCandidate)
//
//  AC-9: a paired device on another network reaches the Mac through the relay, with the same
//  envelope and HMAC · relayHello validation · room isolation · early buffering · verbatim
//  forwarding · peer close · hello timeout · eviction · stale secret = authFailed (no in-band
//  pairing over the relay) · reconnect onto the device's next waiting socket, no duplicates.
//

import Foundation
import Network
import XCTest
@testable import DebugCore

/// A bare WebSocket client: sends binary messages, records what it receives and whether it closed.
private final class RawWS: @unchecked Sendable {
    private let nw: NWConnection
    private let queue = DispatchQueue(label: "raw-ws")
    private let lock = NSLock()
    private var _received: [Data] = []
    private var _closed = false
    private var _ready = false

    init(port: UInt16) {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        nw = NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(port)/")!), using: params)
        nw.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.lock.withLock { self._ready = true }
            case .failed, .cancelled, .waiting: self.lock.withLock { self._closed = true }
            default: break
            }
        }
        nw.start(queue: queue)
        receive()
    }

    var received: [Data] { lock.withLock { _received } }
    var closed: Bool { lock.withLock { _closed } }
    var ready: Bool { lock.withLock { _ready } }

    func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode = .binary) {
        let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
        let ctx = NWConnection.ContentContext(identifier: "m", metadata: [meta])
        nw.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    func cancel() { nw.cancel() }

    private func receive() {
        nw.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || meta?.opcode == .close || (content == nil && context == nil) {
                self.lock.withLock { self._closed = true }
                return
            }
            if let content, meta?.opcode == .binary { self.lock.withLock { self._received.append(content) } }
            self.receive()
        }
    }
}

private final class RelayProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _last: DeviceDirectory.Snapshot?
    private var _records: [DeviceLink.Record] = []

    func handle(_ e: DeviceDirectory.Event) {
        lock.withLock {
            switch e {
            case .deviceUpdated(let s): _last = s
            case .record(_, let r): _records.append(r)
            default: break
            }
        }
    }

    var last: DeviceDirectory.Snapshot? { lock.withLock { _last } }
    var records: [DeviceLink.Record] { lock.withLock { _records } }
}

final class RelayHubTests: XCTestCase {
    private var hub: RelayHub?
    private var device: FakeDevice?
    private var directories: [DeviceDirectory] = []
    private var sockets: [RawWS] = []

    override func tearDown() {
        for d in directories {
            d.stopAll()
            d.queue.sync {}
        }
        device?.stop()
        sockets.forEach { $0.cancel() }
        hub?.stop()
    }

    // MARK: Setup

    private func startHub(_ tweak: (inout RelayHub.Config) -> Void = { _ in }) throws -> (RelayHub, UInt16) {
        var cfg = RelayHub.Config()
        cfg.loopbackOnly = true
        tweak(&cfg)
        let h = RelayHub(config: cfg)
        hub = h
        return (h, try h.start(port: 0))
    }

    private func url(_ port: UInt16) -> URL { URL(string: "ws://127.0.0.1:\(port)/")! }

    private func raw(_ port: UInt16) -> RawWS {
        let s = RawWS(port: port)
        sockets.append(s)
        eventually("raw socket ready") { s.ready }
        return s
    }

    private func makeDirectory(store: PairingStore) -> (DeviceDirectory, RelayProbe) {
        var cfg = DeviceLinkSupervisor.Config(macId: store.macId, macName: "Test Mac", link: .relay)
        cfg.backoff = [0, 0.1, 0.2]
        cfg.reconnectWindow = 30
        cfg.suspendedRetry = 0.3
        cfg.livenessInterval = 0.1
        cfg.handshakeTimeout = 2
        let dir = DeviceDirectory(store: store, macName: "Test Mac", template: cfg)
        let probe = RelayProbe()
        dir.onEvent = { probe.handle($0) }
        directories.append(dir)
        return (dir, probe)
    }

    private func wsConfig() -> WSLink.Config {
        var ws = WSLink.Config()
        ws.pingInterval = 0.3
        ws.connectTimeout = 1
        return ws
    }

    private func room(_ secret: Data) -> String { SessionCrypto.relayRoom(pairingSecret: secret) }

    /// Hub + fake device waiting in its room + a directory dialing the relay path.
    private func liveOverRelay(macSecret: Data? = nil) throws
        -> (RelayHub, FakeDevice, DeviceDirectory, RelayProbe, Data) {
        let macId = UUID()
        let secret = SessionCrypto.makePairingSecret()
        let (h, port) = try startHub()
        let d = try FakeDevice(link: .relay, pairedMacs: [macId: secret])
        device = d
        d.dialRelay(url: url(port), room: room(secret))
        eventually("device waiting") { h.status.waitingDevices == 1 }

        let used = macSecret ?? secret
        let (dir, probe) = makeDirectory(store: InMemoryPairingStore(macId: macId, secrets: [d.deviceId: used]))
        let c = try XCTUnwrap(SessionController.relayCandidate(url: url(port), deviceId: d.deviceId, secret: used,
                                                                wsConfig: wsConfig()))
        dir.upsert(c)
        return (h, d, dir, probe, secret)
    }

    // MARK: relayHello

    func testRelayHelloParsing() throws {
        let r = room(SessionCrypto.makePairingSecret())
        let good = try RelayHub.helloFrame(role: .device, room: r)
        XCTAssertEqual(RelayHub.parseRelayHello(good), Wire.RelayHello(role: .device, room: r))

        let body = try Wire.encode(Wire.RelayHello(role: .mac, room: r))
        let key = SessionCrypto.handshakeKey(pairingSecret: SessionCrypto.makePairingSecret())
        let signed = try WireCodec.seal(type: .relayHello, seq: 0, payload: body, link: .relay, key: key, sign: true)
        XCTAssertNil(RelayHub.parseRelayHello(signed), "the relay holds no key: a signed hello is refused")
        let seq1 = try WireCodec.seal(type: .relayHello, seq: 1, payload: body, link: .relay, key: nil)
        XCTAssertNil(RelayHub.parseRelayHello(seq1))
        let wrongType = try WireCodec.seal(type: .heartbeat, seq: 0, payload: body, link: .lan, key: key)
        XCTAssertNil(RelayHub.parseRelayHello(wrongType))
        for bad in [r.uppercased(), String(r.dropLast()), r + "0", String(repeating: "g", count: 32)] {
            let f = try RelayHub.helloFrame(role: .mac, room: bad)
            XCTAssertNil(RelayHub.parseRelayHello(f), bad)
        }
        XCTAssertNil(RelayHub.parseRelayHello(Data([1, 2])))
    }

    func testRelayCandidateAcceptsOnlyWsURLs() {
        let id = UUID(), secret = SessionCrypto.makePairingSecret()
        XCTAssertNil(SessionController.relayCandidate(url: URL(string: "http://relay.example:51820")!, deviceId: id, secret: secret))
        XCTAssertNil(SessionController.relayCandidate(url: URL(string: "ws:///nohost")!, deviceId: id, secret: secret))
        let c = SessionController.relayCandidate(url: URL(string: "wss://relay.example:51820/")!, deviceId: id, secret: secret)
        XCTAssertEqual(c?.key, "relay:\(id.uuidString)")
        XCTAssertEqual(c?.path, .relay)
        XCTAssertEqual(c?.deviceId, id)
        XCTAssertEqual(DeviceDirectory.wireLink(.relay), .relay)
    }

    // MARK: AC-9

    func testLiveSessionThroughRelayWithHmac() throws {
        let (h, d, dir, probe, _) = try liveOverRelay()
        eventually("live over relay", timeout: 5) { probe.last?.liveness?.kind == .live }
        XCTAssertEqual(dir.snapshot(of: d.deviceId)?.activePath, .relay)
        XCTAssertEqual(h.status.pairs, 1)

        d.log(5)
        eventually("5 records") { probe.records.count == 5 }
        XCTAssertEqual(probe.records.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertGreaterThan(h.status.forwardedBytes, 0)
        eventually("device keeps one waiting socket") { d.waitingRelaySockets == 1 && h.status.waitingDevices == 1 }

        for _ in 0..<DeviceLink.badHmacCloseThreshold { d.sendTampered() }
        eventually("bye badHmac to device") { d.byesFromMac.contains(.badHmac) }
    }

    func testUnknownMacOverRelayIsAuthFailedWithoutInBandPairing() throws {
        // The app forgot this Mac but the Mac still holds a secret. Normally the rooms would not
        // even match; put the device in the Mac's room to reach the handshake, which must fail
        // and must not offer in-band pairing (the relay link never allows it).
        let macId = UUID()
        let stale = SessionCrypto.makePairingSecret()
        let (h, port) = try startHub()
        let d = try FakeDevice(link: .relay, pairedMacs: [:])
        device = d
        d.dialRelay(url: url(port), room: room(stale))
        eventually("device waiting") { h.status.waitingDevices == 1 }
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: stale])
        let (dir, probe) = makeDirectory(store: store)
        dir.upsert(try XCTUnwrap(SessionController.relayCandidate(url: url(port), deviceId: d.deviceId, secret: stale,
                                                                   wsConfig: wsConfig())))
        eventually("authFailed", timeout: 5) { probe.last?.liveness == .disconnected(.authFailed) }
        XCTAssertEqual(store.secret(for: d.deviceId), stale, "no in-band pairing over the relay")
        XCTAssertNil(d.secret(for: macId))
    }

    func testReconnectsOntoTheNextWaitingSocketWithoutDuplicates() throws {
        let (_, d, _, probe, _) = try liveOverRelay()
        eventually("live", timeout: 5) { probe.last?.liveness?.kind == .live }
        d.log(3)
        eventually("3 records") { probe.records.count == 3 }
        let dials = d.relayDials

        d.dropEngagedRelaySockets()
        eventually("live again", timeout: 8) { d.liveCount == 1 && probe.last?.liveness?.kind == .live }
        XCTAssertGreaterThan(d.relayDials, dials)
        d.log(2)
        eventually("5 records") { probe.records.count == 5 }
        XCTAssertEqual(probe.records.map(\.seq), [1, 2, 3, 4, 5], "no loss, no duplicates")
    }

    // MARK: Hub behaviour

    func testDifferentRoomsDoNotMatch() throws {
        let (h, port) = try startHub()
        let a = raw(port), b = raw(port)
        a.send(try RelayHub.helloFrame(role: .device, room: room(SessionCrypto.makePairingSecret())))
        b.send(try RelayHub.helloFrame(role: .mac, room: room(SessionCrypto.makePairingSecret())))
        eventually("both waiting") { h.status.waitingDevices == 1 && h.status.waitingMacs == 1 }
        XCTAssertEqual(h.status.pairs, 0)
        XCTAssertEqual(h.status.rooms, 2)
    }

    func testBuffersEarlyFramesAndForwardsVerbatimBothWays() throws {
        let (h, port) = try startHub()
        let r = room(SessionCrypto.makePairingSecret())
        let mac = raw(port)
        mac.send(try RelayHub.helloFrame(role: .mac, room: r))
        let early = Self.payload(70_000, seed: 3)
        mac.send(early) // sent before the device arrives: buffered
        eventually("mac waiting") { h.status.waitingMacs == 1 }

        let dev = raw(port)
        dev.send(try RelayHub.helloFrame(role: .device, room: r))
        eventually("early frame delivered") { dev.received.count == 1 }
        XCTAssertEqual(dev.received.first, early, "verbatim, hello not forwarded")
        let reply = Data("not even a wire frame".utf8)
        dev.send(reply)
        eventually("reply delivered") { mac.received.count == 1 }
        XCTAssertEqual(mac.received.first, reply)
        XCTAssertEqual(h.status.pairs, 1)

        dev.cancel()
        eventually("peer closed") { mac.closed }
        eventually("pair gone") { h.status.pairs == 0 && h.status.rooms == 0 }
    }

    func testBadFirstFrameTextFrameAndSilenceAreClosed() throws {
        let (h, port) = try startHub { $0.helloTimeout = 0.3 }
        let notHello = raw(port)
        notHello.send(Data([0x01, 0x00, 0x00, 0x00, 0x00]))
        let text = raw(port)
        text.send(Data("hi".utf8), opcode: .text)
        let silent = raw(port)
        eventually("all closed") { notHello.closed && text.closed && silent.closed }
        XCTAssertGreaterThanOrEqual(h.status.rejected, 3)
        XCTAssertEqual(h.status.rooms, 0)
    }

    func testOldestWaitingSocketIsEvicted() throws {
        let (h, port) = try startHub { $0.maxWaitingPerRole = 1 }
        let r = room(SessionCrypto.makePairingSecret())
        let first = raw(port), second = raw(port)
        first.send(try RelayHub.helloFrame(role: .device, room: r))
        eventually("first waiting") { h.status.waitingDevices == 1 }
        second.send(try RelayHub.helloFrame(role: .device, room: r))
        eventually("first evicted") { first.closed }
        XCTAssertFalse(second.closed)
        XCTAssertEqual(h.status.waitingDevices, 1)

        let mac = raw(port)
        mac.send(try RelayHub.helloFrame(role: .mac, room: r))
        eventually("paired with the newest") { h.status.pairs == 1 }
        mac.send(Data([9]))
        eventually("second gets it") { second.received == [Data([9])] }
    }
}
