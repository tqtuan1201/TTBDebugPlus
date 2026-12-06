//
//  FakeDevice.swift
//  DebugCoreTests — a loopback WebSocket "app" that speaks the device side of PROTOCOL.md
//
//  Enough of the device to drive `DeviceLink` / `DeviceLinkSupervisor` end to end, mirroring
//  TTBaseUIKit `SessionCore` + `Outbox`:
//  - hello → paired key for this macId, else UNPAIRED_KEY (`SessionCore.handleHello`):
//    paired → helloAck; unpaired → `needsPair` on USB/Sim (re-pair replaces an old secret) or
//    `bye{pairRequired}` on LAN/relay; neither key → `bye{badHmac}`. pairRequest → pairResult.
//  - Several paths at once (`openPath(link:)` = another listener on another `WireLink`);
//    `closePath` drops one like a pulled cable. `maxControl` live control links, then `bye{busy}`.
//  - resume → backlog of the current ring after `lastSeqReceived`, then `prev` records the Mac
//    misses as `replay` frames on a reserved seq block, then live records.
//  - heartbeats on a timer (can be stopped = breakpoint), appState, bye, kill, restart.
//  - Relay (§8, like TTBaseUIKit `RelayLink`): `dialRelay` keeps exactly one waiting socket per
//    room; the first message on it marks it in use and a new waiting socket opens at once.
//  Everything runs on `queue`; test-facing reads go through `queue.sync`.
//

import CryptoKit
import Foundation
import Network
import XCTest
@testable import DebugCore

final class FakeDevice: @unchecked Sendable {
    struct Stored {
        var seq: UInt64
        var body: Data
    }

    private final class Conn {
        enum Phase {
            case awaitingHello
            case awaitingPair(key: SymmetricKey, macId: UUID)
            case live(key: SymmetricKey)
        }

        let nw: NWConnection
        let link: WireLink
        let port: UInt16
        var phase: Phase = .awaitingHello
        var control = SeqCounter()
        var reader = WireReader()
        var resumed = false
        var cursor: UInt64 = 0
        var closed = false
        /// Relay socket that has not received anything yet.
        var relayWaiting = false
        var isRelay = false
        /// Set by `hello`; media links take screenshot requests only (PROTOCOL §5).
        var channel: Wire.Channel = .control

        init(_ nw: NWConnection, link: WireLink, port: UInt16) {
            self.nw = nw
            self.link = link
            self.port = port
        }

        var sessionKey: SymmetricKey? {
            if case .live(let key) = phase { return key }
            return nil
        }
    }

    let queue = DispatchQueue(label: "fake-device")
    let deviceId = UUID()
    let deviceName = "Dev iPhone"
    let link: WireLink
    private let listener: NWListener
    private var extraListeners: [UInt16: NWListener] = [:]
    private var mainPort: UInt16 = 0
    private var closedPorts: Set<UInt16> = []
    private var conns: [Conn] = []

    // Device state
    private(set) var sessionId = UUID()
    private var prevSessionId: UUID?
    private var current: [Stored] = []
    private var prev: [Stored] = []
    private var dataCounter = SeqCounter()
    private var pairedMacs: [UUID: Data]
    /// Every binary frame the Mac sent, as received (AC-27: the QR secret is never among them).
    private var inbound: [Data] = []
    private var heartbeatTimer: DispatchSourceTimer?

    // Behaviour switches (set through `configure`)
    private var heartbeatsOn = true
    private var mainLagMs = 0
    private var appState: Wire.AppState = .active
    private var accepting = true
    private var silent = false
    private var replayAll = false
    private var rejectPairing = false
    private var maxControl = 2

    // What the Mac sent
    private var _acks: [UInt64] = []
    private var _heartbeatAcks = 0
    private var _resumes: [Wire.Resume] = []
    private var _byes: [Wire.Bye.Reason] = []
    private var _connections = 0
    private var _commands: [String] = []
    private var _screenshotRequests = 0
    /// JPEG bytes answered to a `screenshotRequest` on the media channel.
    static let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])

    init(link: WireLink = .simulator, pairedMacs: [UUID: Data] = [:], autoReplyPing: Bool = true,
         heartbeatInterval: TimeInterval = 0.2) throws {
        self.link = link
        self.pairedMacs = pairedMacs
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        ws.maximumMessageSize = 17 * 1024 * 1024
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        self.autoReplyPing = autoReplyPing
        startHeartbeats(every: heartbeatInterval)
    }

    private let autoReplyPing: Bool

    private func makeListener() throws -> NWListener {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        ws.maximumMessageSize = 17 * 1024 * 1024
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: params)
    }

    private func run(_ l: NWListener, link: WireLink) throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        l.newConnectionHandler = { [weak self, weak l] nw in
            guard let self, let port = l?.port?.rawValue else { return nw.forceCancel() }
            self.accept(nw, link: link, port: port)
        }
        l.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = l.port?.rawValue else {
            throw XCTSkip("loopback listener did not start")
        }
        return port
    }

    deinit { heartbeatTimer?.cancel() }

    /// Starts listening and returns the port.
    func start() throws -> UInt16 {
        let port = try run(listener, link: link)
        queue.sync { mainPort = port }
        return port
    }

    /// Another path to the same app (e.g. LAN next to USB), with its own `WireLink`.
    func openPath(link: WireLink) throws -> UInt16 {
        let l = try makeListener()
        let port = try run(l, link: link)
        queue.sync { extraListeners[port] = l }
        return port
    }

    /// The path is gone (cable pulled, Wi-Fi off): no new connections, open ones reset.
    func closePath(_ port: UInt16) {
        queue.sync {
            closedPorts.insert(port)
            extraListeners.removeValue(forKey: port)?.cancel()
            for c in conns where c.port == port {
                c.closed = true
                c.nw.forceCancel()
            }
            conns.removeAll { $0.port == port }
        }
    }

    func stop() {
        queue.sync {
            relayTarget = nil
            heartbeatTimer?.cancel()
            conns.forEach { $0.nw.forceCancel() }
            conns = []
            extraListeners.values.forEach { $0.cancel() }
            extraListeners = [:]
        }
        listener.cancel()
    }

    // MARK: Test controls

    struct Switches {
        var heartbeats: Bool?
        var mainLagMs: Int?
        var accepting: Bool?
        var silent: Bool?
        var replayAll: Bool?
        var rejectPairing: Bool?
        var maxControl: Int?
    }

    func configure(_ s: Switches) {
        queue.sync {
            if let v = s.heartbeats { heartbeatsOn = v }
            if let v = s.mainLagMs { mainLagMs = v }
            if let v = s.accepting { accepting = v }
            if let v = s.silent { silent = v }
            if let v = s.replayAll { replayAll = v }
            if let v = s.rejectPairing { rejectPairing = v }
            if let v = s.maxControl { maxControl = v }
        }
    }

    /// Writes `count` records to the current ring and pushes them to caught-up links.
    func log(_ count: Int) {
        queue.sync {
            for _ in 0 ..< count {
                let seq = dataCounter.next()
                current.append(Stored(seq: seq, body: Data("rec-\(sessionId.uuidString.prefix(4))-\(seq)".utf8)))
            }
            for c in liveConns where c.resumed { pushLive(c) }
        }
    }

    func setAppState(_ state: Wire.AppState) {
        queue.sync {
            appState = state
            for c in liveConns { sendControl(.appState, Wire.AppStateMessage(state: state), on: c) }
        }
    }

    /// `bye` on every live link, then close them (suspend / stop / …).
    func bye(_ reason: Wire.Bye.Reason) {
        queue.sync {
            for c in liveConns {
                sendControl(.bye, Wire.Bye(reason: reason), on: c)
                closeGracefully(c)
            }
        }
    }

    /// App killed: TCP reset, no close frame.
    func kill() {
        queue.sync {
            conns.forEach { $0.closed = true; $0.nw.forceCancel() }
            conns = []
        }
    }

    /// App relaunched: kill, then a new session whose `prev` is the old one (`prev.ring` kept).
    func restart() {
        kill()
        queue.sync {
            prevSessionId = sessionId
            prev = current
            sessionId = UUID()
            current = []
            dataCounter = SeqCounter()
        }
    }

    // MARK: Relay (device side, §8)

    private var relayTarget: (url: URL, room: String)?
    private var _relayDials = 0

    /// Opens the waiting socket for `room` on the relay at `url`, and keeps one open from then on.
    func dialRelay(url: URL, room: String) {
        queue.sync {
            relayTarget = (url, room)
            openRelaySocket()
        }
    }

    /// Resets the relay sockets in use (network change); the waiting one stays.
    func dropEngagedRelaySockets() {
        queue.sync {
            for c in conns where c.isRelay && !c.relayWaiting {
                c.closed = true
                c.nw.forceCancel()
            }
            conns.removeAll { $0.isRelay && $0.closed }
        }
    }

    /// Relay sockets opened so far.
    var relayDials: Int { queue.sync { _relayDials } }
    var waitingRelaySockets: Int { queue.sync { conns.filter { $0.isRelay && $0.relayWaiting && !$0.closed }.count } }

    private func openRelaySocket() {
        guard let target = relayTarget else { return }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        ws.maximumMessageSize = 17 * 1024 * 1024
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let nw = NWConnection(to: .url(target.url), using: params)
        let c = Conn(nw, link: .relay, port: 0)
        c.isRelay = true
        c.relayWaiting = true
        conns.append(c)
        _relayDials += 1
        nw.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready:
                if let hello = try? RelayHub.helloFrame(role: .device, room: target.room) { self.write(hello, on: c) }
            case .failed, .waiting, .cancelled:
                self.relayClosed(c)
            default:
                break
            }
        }
        nw.start(queue: queue)
        receive(c)
    }

    private func relayClosed(_ c: Conn) {
        let wasWaiting = c.relayWaiting
        c.relayWaiting = false
        c.closed = true
        c.nw.stateUpdateHandler = nil
        c.nw.forceCancel()
        conns.removeAll { $0 === c }
        guard wasWaiting else { return }
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.relayTarget != nil,
                  !self.conns.contains(where: { $0.isRelay && $0.relayWaiting }) else { return }
            self.openRelaySocket()
        }
    }

    /// The user scanned the Mac's QR (§6.3): the app stores the secret it read off the screen.
    func scanQR(macId: UUID, secret: Data) {
        queue.sync { pairedMacs[macId] = secret }
    }

    /// Everything the Mac sent so far, frame by frame.
    var receivedFrames: [Data] { queue.sync { inbound } }

    /// The app forgot this Mac (reinstalled, "Unpair" in the app).
    func forget(macId: UUID) {
        queue.sync { _ = pairedMacs.removeValue(forKey: macId) }
    }

    /// Live connections per path port.
    func liveCount(port: UInt16) -> Int { queue.sync { liveConns.filter { $0.port == port }.count } }

    /// A heartbeat signed with the wrong key on every live link.
    func sendTampered() {
        queue.sync {
            for c in liveConns {
                let body = try! Wire.encode(Wire.Heartbeat(appState: .active, mainLagMs: 0, t: Wire.nowMs()))
                let data = try! WireCodec.seal(type: .heartbeat, seq: c.control.next(), payload: body, link: c.link,
                                               key: SymmetricKey(size: .bits256), sign: true)
                write(data, on: c)
            }
        }
    }

    var acks: [UInt64] { queue.sync { _acks } }
    var heartbeatAcks: Int { queue.sync { _heartbeatAcks } }
    var resumes: [Wire.Resume] { queue.sync { _resumes } }
    var byesFromMac: [Wire.Bye.Reason] { queue.sync { _byes } }
    var connections: Int { queue.sync { _connections } }
    var liveCount: Int { queue.sync { liveConns.count } }
    func secret(for macId: UUID) -> Data? { queue.sync { pairedMacs[macId] } }
    var currentSessionId: UUID { queue.sync { sessionId } }

    // MARK: Connections

    private var liveConns: [Conn] { conns.filter { !$0.closed && $0.sessionKey != nil && $0.channel == .control } }
    private var mediaConns: [Conn] { conns.filter { !$0.closed && $0.sessionKey != nil && $0.channel == .media } }
    var mediaCount: Int { queue.sync { mediaConns.count } }
    /// Names of the commands received on the control channel.
    var commandsReceived: [String] { queue.sync { _commands } }
    var screenshotRequests: Int { queue.sync { _screenshotRequests } }

    private func accept(_ nw: NWConnection, link: WireLink, port: UInt16) {
        guard accepting, !closedPorts.contains(port) else { return nw.forceCancel() }
        let c = Conn(nw, link: link, port: port)
        conns.append(c)
        _connections += 1
        nw.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .failed, .cancelled: self.drop(c)
            default: break
            }
        }
        nw.start(queue: queue)
        receive(c)
    }

    private func drop(_ c: Conn) {
        c.closed = true
        conns.removeAll { $0 === c }
    }

    private func receive(_ c: Conn) {
        c.nw.receiveMessage { [weak self, weak c] content, context, _, error in
            guard let self, let c, !c.closed else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if c.isRelay, error != nil || meta?.opcode == .close { return self.relayClosed(c) }
            // The Mac closed it (a media link it no longer needs, a cancelled dial): gone.
            if error != nil || meta?.opcode == .close { c.nw.cancel(); return self.drop(c) }
            if meta?.opcode == .binary, let content { self.frame(content, on: c) }
            if context == nil, content == nil { return }
            self.receive(c)
        }
    }

    private func frame(_ data: Data, on c: Conn) {
        inbound.append(data)
        if c.relayWaiting { // §8: in use now; open the next waiting socket
            c.relayWaiting = false
            openRelaySocket()
        }
        guard !silent, let frame = try? WireCodec.parse(data) else { return }
        switch c.phase {
        case .awaitingHello:
            guard frame.type == .hello else { return }
            hello(frame, on: c)
        case .awaitingPair(let key, let macId):
            guard frame.type == .pairRequest else { return }
            pairRequest(frame, key: key, macId: macId, on: c)
        case .live(let key):
            guard (try? WireCodec.verify(frame, link: c.link, key: key)) != nil,
                  let message = try? c.reader.read(frame) else { return }
            live(message, on: c)
        }
    }

    // MARK: Handshake (device side)

    private func hello(_ frame: WireFrame, on c: Conn) {
        var r = WireReader()
        guard let m = try? r.read(frame), let hello = try? Wire.decode(Wire.Hello.self, from: m.body) else { return }
        guard hello.protoVer == Wire.protoVer else { return byeAndClose(.protoMismatch, key: SessionCrypto.unpairedKey, on: c) }
        let link = c.link
        c.channel = hello.channel
        let stored = pairedMacs[hello.macId]
        var secret: Data?
        var k0 = SessionCrypto.unpairedKey
        if let stored, (try? WireCodec.verify(frame, link: link, key: SessionCrypto.handshakeKey(pairingSecret: stored))) != nil {
            secret = stored
            k0 = SessionCrypto.handshakeKey(pairingSecret: stored)
        } else if (try? WireCodec.verify(frame, link: link, key: SessionCrypto.unpairedKey)) == nil {
            return byeAndClose(.badHmac, key: SessionCrypto.handshakeKey(pairingSecret: stored), on: c)
        }
        if hello.channel == .control, liveConns.count >= maxControl { return byeAndClose(.busy, key: k0, on: c) }

        let nonceD = SessionCrypto.makeNonce()
        var ack = Wire.HelloAck(appInfo: .init(build: "1", bundleId: "com.example.fake", version: "1.0"),
                                deviceId: deviceId, deviceName: deviceName, isSimulator: link == .simulator,
                                model: "iPhone", needsPair: nil, nonceD: nonceD, osVersion: "26.0", pid: 4242,
                                prevSessionId: prevSessionId, sessionId: sessionId, simUDID: nil)
        if secret == nil {
            guard link.allowsInBandPairing, hello.channel == .control else { return byeAndClose(.pairRequired, key: SessionCrypto.unpairedKey, on: c) }
            ack.needsPair = true
            ack.prevSessionId = nil
            sendHandshake(.helloAck, ack, key: k0, on: c)
            c.phase = .awaitingPair(key: SessionCrypto.sessionKey(k0: k0, nonceM: hello.nonceM, nonceD: nonceD,
                                                                  channel: hello.channel), macId: hello.macId)
            return
        }
        sendHandshake(.helloAck, ack, key: k0, on: c)
        c.phase = .live(key: SessionCrypto.sessionKey(k0: k0, nonceM: hello.nonceM, nonceD: nonceD, channel: hello.channel))
    }

    private func pairRequest(_ frame: WireFrame, key: SymmetricKey, macId: UUID, on c: Conn) {
        var r = WireReader()
        guard frame.seq == 0, (try? WireCodec.verify(frame, link: c.link, key: key)) != nil,
              let m = try? r.read(frame), let req = try? Wire.decode(Wire.PairRequest.self, from: m.body) else { return }
        guard !rejectPairing, req.macId == macId, req.secret.count == SessionCrypto.secretSize else {
            sendHandshake(.pairResult, Wire.PairResult(ok: false, reason: "badSecret"), key: key, on: c)
            return
        }
        pairedMacs[macId] = req.secret
        sendHandshake(.pairResult, Wire.PairResult(ok: true, reason: nil), key: key, on: c)
        c.phase = .awaitingHello
    }

    private func byeAndClose(_ reason: Wire.Bye.Reason, key: SymmetricKey, on c: Conn) {
        sendHandshake(.bye, Wire.Bye(reason: reason), key: key, on: c)
        closeGracefully(c)
    }

    // MARK: Live

    private func live(_ m: WireMessage, on c: Conn) {
        switch m.type {
        case .resume:
            guard !c.resumed, let resume = try? Wire.decode(Wire.Resume.self, from: m.body) else { return }
            _resumes.append(resume)
            resumeReceived(resume, on: c)
        case .ack:
            if let v = try? Wire.readVarintPayload(m.body) { _acks.append(v) }
        case .heartbeatAck:
            _heartbeatAcks += 1
        case .bye:
            if let bye = try? Wire.decode(Wire.Bye.self, from: m.body) { _byes.append(bye.reason) }
            c.closed = true
            c.nw.cancel()
        case .command:
            guard c.channel == .control, let cmd = try? Wire.decode(Wire.Command.self, from: m.body) else { return }
            _commands.append(cmd.name)
            sendLive(.commandResult, Self.commandResult(cmd), on: c)
        case .screenshotRequest:
            guard c.channel == .media, let req = try? Wire.decode(Wire.ScreenshotRequest.self, from: m.body) else { return }
            _screenshotRequests += 1
            let body = ScreenshotChunkHeader(id: req.id, width: 390, height: 844).encode(jpeg: Self.fakeJPEG)
            sendLive(.screenshotChunk, raw: body, on: c)
        default:
            break
        }
    }

    /// Same answers as the SDK's `CommandHandler` (PROTOCOL §9).
    static func commandResult(_ cmd: Wire.Command) -> Wire.CommandResult {
        switch cmd.name {
        case "ping":
            return Wire.CommandResult(data: .object(["t": .int(Wire.nowMs())]), error: nil, id: cmd.id, ok: true)
        case "setAppearance":
            guard let style = cmd.args?["style"]?.stringValue, ["light", "dark", "system"].contains(style) else {
                return Wire.CommandResult(data: nil, error: "badArgs", id: cmd.id, ok: false)
            }
            return Wire.CommandResult(data: .object(["style": .string(style)]), error: nil, id: cmd.id, ok: true)
        default:
            return Wire.CommandResult(data: nil, error: "unknownCommand", id: cmd.id, ok: false)
        }
    }

    /// Outbox.resume + refill, all at once (small rings).
    private func resumeReceived(_ resume: Wire.Resume, on c: Conn) {
        c.resumed = true
        let knows = resume.sessionId == sessionId
        c.cursor = knows ? (resume.lastSeqReceived ?? 0) : 0
        // 1. backlog of the current ring
        pushLive(c)
        // 2. prev.ring as replay frames on a reserved block
        if let prevId = prevSessionId, let asked = resume.prev, asked.sessionId == prevId {
            let missing = replayAll ? prev : prev.filter { $0.seq > asked.lastSeqReceived }
            for rec in missing {
                let seq = dataCounter.next()
                sendRecord(rec.body, seq: seq, replay: .init(originSessionId: prevId, originSeq: rec.seq), on: c)
            }
            c.cursor = max(c.cursor, dataCounter.last)
        }
    }

    private func pushLive(_ c: Conn) {
        for rec in current where rec.seq > c.cursor {
            sendRecord(rec.body, seq: rec.seq, replay: nil, on: c)
            c.cursor = rec.seq
        }
    }

    private func sendRecord(_ body: Data, seq: UInt64, replay: WireMessage.Replay?, on c: Conn) {
        guard let key = c.sessionKey,
              let frames = try? WireCodec.encode(WireMessage(type: .consoleLog, body: body, replay: replay),
                                                 link: c.link, key: key, nextSeq: { seq }) else { return }
        frames.forEach { write($0, on: c) }
    }

    private func startHeartbeats(every interval: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self, self.heartbeatsOn else { return }
            let hb = Wire.Heartbeat(appState: self.appState, mainLagMs: self.mainLagMs, t: Wire.nowMs())
            for c in self.liveConns { self.sendControl(.heartbeat, hb, on: c) }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    // MARK: Send

    private func sendControl<T: Encodable>(_ type: WireType, _ value: T, on c: Conn) {
        guard let key = c.sessionKey, let body = try? Wire.encode(value),
              let data = try? WireCodec.seal(type: type, seq: c.control.next(), payload: body, link: c.link, key: key, sign: true)
        else { return }
        write(data, on: c)
    }

    private func sendLive<T: Encodable>(_ type: WireType, _ value: T, on c: Conn) {
        guard let body = try? Wire.encode(value) else { return }
        sendLive(type, raw: body, on: c)
    }

    private func sendLive(_ type: WireType, raw body: Data, on c: Conn) {
        guard let key = c.sessionKey,
              let frames = try? WireCodec.encode(WireMessage(type: type, body: body), link: c.link, key: key,
                                                 nextSeq: { c.control.next() }) else { return }
        frames.forEach { write($0, on: c) }
    }

    private func sendHandshake<T: Encodable>(_ type: WireType, _ value: T, key: SymmetricKey, on c: Conn) {
        guard let body = try? Wire.encode(value),
              let data = try? WireCodec.seal(type: type, seq: 0, payload: body, link: c.link, key: key, sign: true) else { return }
        write(data, on: c)
    }

    private func write(_ data: Data, on c: Conn) {
        let ctx = NWConnection.ContentContext(identifier: "bin", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        c.nw.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func closeGracefully(_ c: Conn) {
        c.closed = true
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        c.nw.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { [nw = c.nw] _ in nw.cancel() })
    }
}
