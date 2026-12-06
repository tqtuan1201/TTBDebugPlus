//
//  DeviceLink.swift
//  DebugCore — PROTOCOL.md §3.3, §5, §6, §7; 2-TECH_DESIGN.md §5: one connection to one device
//
//  A `DeviceLink` drives one `WSLink` through the Mac side of the handshake and then
//  runs the live session on it:
//
//    hello (K0) → helloAck (K0) ─┬─ needsPair (USB/Sim): pairRequest → pairResult → hello again
//                                └─ sessionKey = HKDF(K0, nonceM‖nonceD) → resume → live
//
//  Live: receive order parse → HMAC → seq gate → read → dispatch (§3.3); ring records are
//  acknowledged every 250 ms / 256 frames (§7.1); each heartbeat gets a `heartbeatAck`.
//  A stale device never closes the link here: Paused / Hang are read from `signals`
//  by `DeviceLinkSupervisor` (AC-11, AC-12). After a `bye` the link sends nothing more (§7.5).
//
//  Everything runs on the `WSLink`'s queue.
//

import CryptoKit
import Foundation
import os

/// State is confined to `queue`; `phase`, `tracker` and `signals` are lock-protected snapshots.
final class DeviceLink: @unchecked Sendable {
    struct Config: Sendable {
        var link: WireLink
        var channel: Wire.Channel = .control
        var macId: UUID
        var macName: String
        /// Pairing secret for this (Mac, device) pair; nil = unpaired (K0 = `unpairedKey`).
        var pairingSecret: Data?
        /// Media channel only: the control session it belongs to.
        var sessionId: UUID?
        /// From `start()` to live (pairing included).
        var handshakeTimeout: TimeInterval = 5
        /// In-band pairing on `helloAck{needsPair}` (§6.4). Only honoured on USB / Simulator.
        var allowInBandPairing = true
    }

    enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case awaitingHelloAck
        case pairing
        case live
        case closed(CloseCause)
    }

    enum CloseCause: Equatable, Sendable {
        case cancelled
        case transport(WSLink.CloseReason)
        /// The device said `bye`; nothing more was sent.
        case byeReceived(Wire.Bye.Reason)
        /// The Mac said `bye` (bad HMAC from the device).
        case byeSent(Wire.Bye.Reason)
        case handshakeTimeout
        case pairingFailed(String?)
        case protocolError(String)

        /// Best guess for `LivenessInput.failureReason`.
        var disconnectHint: DisconnectReason? {
            switch self {
            case .cancelled: return nil
            case .transport(let r): return r.disconnectHint
            case .byeReceived(let r), .byeSent(let r): return DisconnectReason(bye: r)
            case .handshakeTimeout, .protocolError: return .noResponse
            case .pairingFailed: return .pairRequired
            }
        }
    }

    /// One ring record, attributed to the session it was produced in.
    struct Record: Equatable, Sendable {
        var type: WireType
        var body: Data
        /// Origin session (the replay header's id for a replayed record).
        var sessionId: UUID
        /// Origin seq in that session.
        var seq: UInt64
        var isReplay: Bool
    }

    enum Event: Sendable {
        case connected(Wire.HelloAck)
        /// In-band pairing succeeded; the caller stores the secret (Keychain, C5).
        case paired(deviceId: UUID, secret: Data)
        case record(Record)
        case heartbeat(Wire.Heartbeat)
        case appState(Wire.AppState)
        /// Any other live message (commandResult, screenshotChunk, unknown types…).
        case message(WireMessage)
        case closed(CloseCause)
    }

    /// Inputs for `LivenessEvaluator`, read by `DeviceLinkSupervisor` once a second.
    struct Signals: Equatable, Sendable {
        var pongAge: TimeInterval = 0
        var heartbeatAge: TimeInterval = 0
        var mainLagMs = 0
        var appState: Wire.AppState = .active
        var backgroundSince: TimeInterval?
        /// Last ping→pong round trip; nil until the first pong (diagnostics only).
        var rtt: TimeInterval?
    }

    var onEvent: ((Event) -> Void)?

    let config: Config
    let queue: DispatchQueue
    private let ws: WSLink
    private let clock: () -> TimeInterval

    private static let log = Logger(subsystem: "com.ttbdebugplus", category: "DeviceLink")
    private let lock = NSLock()
    private var _phase: Phase = .idle
    private var _tracker: ResumeTracker
    private var _helloAck: Wire.HelloAck?

    private var secret: Data?
    private var k0 = SessionCrypto.unpairedKey
    private var nonceM = Data()
    private var pairKey: SymmetricKey?
    private var pendingSecret: Data?
    private var pairedOnce = false
    private var sessionKey: SymmetricKey?
    private var outSeq = SeqCounter()
    private var reader = WireReader()
    private var ackScheduler = AckScheduler()
    private var ackTimer: DispatchSourceTimer?
    private var handshakeTimer: DispatchWorkItem?

    private var lastHeartbeatAt: TimeInterval = 0
    private var mainLagMs = 0
    /// Bad-HMAC frames in a row since the last verified one (live only).
    private var badHmacStreak = 0
    private var appState: Wire.AppState = .active
    private var backgroundSince: TimeInterval?

    init(transport: WSLink, config: Config, tracker: ResumeTracker = ResumeTracker(),
         clock: @escaping () -> TimeInterval = DeviceLink.uptime) {
        self.ws = transport
        self.config = config
        self.queue = transport.queue
        self.clock = clock
        self._tracker = tracker
        self.secret = config.pairingSecret
    }

    /// Consecutive bad-HMAC frames after live that close the link.
    static let badHmacCloseThreshold = 3

    static func uptime() -> TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    var phase: Phase { lock.withLock { _phase } }
    /// The resume state; hand it to the next link so `resume` continues from here (§7.2).
    var tracker: ResumeTracker { lock.withLock { _tracker } }
    var helloAck: Wire.HelloAck? { lock.withLock { _helloAck } }
    var link: WireLink { config.link }

    /// Call on `queue`.
    var signals: Signals {
        let now = clock()
        return Signals(pongAge: ws.pongAge, heartbeatAge: max(0, now - lastHeartbeatAt), mainLagMs: mainLagMs,
                       appState: appState, backgroundSince: backgroundSince, rtt: ws.lastRTT)
    }

    func start() {
        queue.async { [self] in
            guard self.phase == .idle else { return }
            self.ws.onState = { [weak self] in self?.transportChanged($0) }
            self.ws.onMessage = { [weak self] in self?.received($0) }
            self.setPhase(.connecting)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.isHandshaking else { return }
                self.finish(.handshakeTimeout)
            }
            self.handshakeTimer = timeout
            self.queue.asyncAfter(deadline: .now() + self.config.handshakeTimeout, execute: timeout)
            self.ws.start()
        }
    }

    func cancel() {
        queue.async { self.finish(.cancelled) }
    }

    /// Sends a live message (command, screenshotRequest…). False when not live.
    @discardableResult
    func send(_ type: WireType, body: Data) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard phase == .live, let sessionKey else { return false }
        guard let frames = try? WireCodec.encode(WireMessage(type: type, body: body), link: config.link,
                                                 key: sessionKey, nextSeq: { outSeq.next() }) else { return false }
        frames.forEach { ws.send($0) }
        return true
    }

    // MARK: Transport

    private var isHandshaking: Bool {
        switch phase {
        case .connecting, .awaitingHelloAck, .pairing: return true
        default: return false
        }
    }

    private func transportChanged(_ state: WSLink.State) {
        switch state {
        case .ready:
            guard phase == .connecting else { return }
            sendHello()
        case .closed(let reason):
            finish(.transport(reason))
        default:
            break
        }
    }

    // MARK: Handshake (§6.2, §6.4)

    private func sendHello() {
        k0 = SessionCrypto.handshakeKey(pairingSecret: secret)
        nonceM = SessionCrypto.makeNonce()
        let hello = Wire.Hello(channel: config.channel, macId: config.macId, macName: config.macName, nonceM: nonceM,
                               protoVer: Wire.protoVer, sessionId: config.sessionId, ts: Wire.nowMs())
        guard sendFrame(.hello, hello, seq: 0, key: k0) else { return finish(.protocolError("hello encode")) }
        setPhase(.awaitingHelloAck)
    }

    private func helloAckReceived(_ frame: WireFrame) {
        guard frame.seq == 0, let ack = decodeHandshake(Wire.HelloAck.self, frame) else {
            return finish(.protocolError("bad helloAck"))
        }
        if ack.needsPair == true {
            return startPairing(ack)
        }
        sessionKey = SessionCrypto.sessionKey(k0: k0, nonceM: nonceM, nonceD: ack.nonceD, channel: config.channel)
        handshakeTimer?.cancel()
        handshakeTimer = nil
        lock.withLock { _helloAck = ack }
        let now = clock()
        lastHeartbeatAt = now
        setPhase(.live)

        if config.channel == .control {
            let resume = lock.withLock { _tracker.beginSession(ack) }
            ackScheduler = AckScheduler(lastSent: tracker.currentLastSeq, now: now)
            guard sendFrame(.resume, resume, seq: outSeq.next(), key: sessionKey) else {
                return finish(.protocolError("resume encode"))
            }
            startAckTimer()
        }
        onEvent?(.connected(ack))
    }

    private func startPairing(_ ack: Wire.HelloAck) {
        guard secret == nil, !pairedOnce, config.allowInBandPairing, config.link.allowsInBandPairing,
              config.channel == .control else {
            return finish(.pairingFailed("needsPair"))
        }
        let key = SessionCrypto.sessionKey(k0: SessionCrypto.unpairedKey, nonceM: nonceM, nonceD: ack.nonceD,
                                           channel: config.channel)
        let newSecret = SessionCrypto.makePairingSecret()
        pairKey = key
        pendingSecret = newSecret
        lock.withLock { _helloAck = ack }
        let request = Wire.PairRequest(macId: config.macId, macName: config.macName, secret: newSecret)
        guard sendFrame(.pairRequest, request, seq: 0, key: key) else { return finish(.protocolError("pairRequest")) }
        setPhase(.pairing)
    }

    private func pairResultReceived(_ frame: WireFrame) {
        guard frame.seq == 0, let result = decodeHandshake(Wire.PairResult.self, frame),
              let newSecret = pendingSecret, let deviceId = helloAck?.deviceId else {
            return finish(.pairingFailed("bad pairResult"))
        }
        guard result.ok else { return finish(.pairingFailed(result.reason)) }
        secret = newSecret
        pendingSecret = nil
        pairKey = nil
        pairedOnce = true
        onEvent?(.paired(deviceId: deviceId, secret: newSecret))
        sendHello() // same connection, signed with the new secret
    }

    private func decodeHandshake<T: Decodable>(_ type: T.Type, _ frame: WireFrame) -> T? {
        var r = WireReader()
        guard let message = try? r.read(frame) else { return nil }
        return try? Wire.decode(type, from: message.body)
    }

    // MARK: Receive (§3.3)

    private func received(_ data: Data) {
        guard let frame = try? WireCodec.parse(data) else {
            return finish(.protocolError("unparseable frame"))
        }
        switch phase {
        case .awaitingHelloAck, .pairing:
            receivedBeforeLive(frame)
        case .live:
            receivedLive(frame)
        default:
            break
        }
    }

    private func receivedBeforeLive(_ frame: WireFrame) {
        let key = phase == .pairing ? (pairKey ?? k0) : k0
        if frame.type == .bye {
            // The device signs an early `bye` with its own candidate key (the stored secret or
            // UNPAIRED_KEY), which may not be ours: accept either; anything else just closes.
            let ok = (try? WireCodec.verify(frame, link: config.link, key: key)) != nil
                || (try? WireCodec.verify(frame, link: config.link, key: SessionCrypto.unpairedKey)) != nil
                || (try? WireCodec.verify(frame, link: config.link, key: k0)) != nil
            if ok, let bye = decodeHandshake(Wire.Bye.self, frame) { return finish(.byeReceived(bye.reason)) }
            // A bye we cannot verify was signed with a key we do not hold: the device keeps a
            // different secret for this Mac (e.g. a QR pairing replaced it on the device only).
            // Treat it as badHmac so USB/Sim re-pairs in-band and LAN reads "Authentication
            // failed", not "App exited" (F2 matrix #4 on a real device).
            Self.log.warning("AC-28: unverifiable bye before live on \(self.config.link.rawValue, privacy: .public)")
            return finish(.byeReceived(.badHmac))
        }
        do {
            try WireCodec.verify(frame, link: config.link, key: key)
        } catch {
            Self.log.warning("AC-28: bad HMAC on \(frame.type.rawValue, privacy: .public) before live; closing")
            return finish(.byeSent(.badHmac))
        }
        switch (phase, frame.type) {
        case (.awaitingHelloAck, .helloAck): helloAckReceived(frame)
        case (.pairing, .pairResult): pairResultReceived(frame)
        default: break // nothing else belongs before live; drop
        }
    }

    private func receivedLive(_ frame: WireFrame) {
        do {
            try WireCodec.verify(frame, link: config.link, key: sessionKey)
        } catch {
            // One forged or corrupted frame must not end a working session (an on-path peer
            // could otherwise close it at will): drop it. Only a run of them means the keys
            // really differ, and then the link closes with bye{badHmac} as §3.3 says.
            badHmacStreak += 1
            guard badHmacStreak >= Self.badHmacCloseThreshold else {
                Self.log.warning("AC-28: dropped \(frame.type.rawValue, privacy: .public) with bad HMAC (\(self.badHmacStreak, privacy: .public) in a row)")
                return
            }
            Self.log.warning("AC-28: \(self.badHmacStreak, privacy: .public) bad-HMAC frames in a row; closing")
            return finish(.byeSent(.badHmac))
        }
        badHmacStreak = 0
        let (verdict, seqBefore) = lock.withLock {
            let before = _tracker.currentLastSeq
            return (_tracker.accept(type: frame.type, seq: frame.seq, handshakeComplete: true), before)
        }
        guard verdict.isAccepted else { // §5: drop, do not close
            Self.log.warning("AC-28: dropped \(frame.type.rawValue, privacy: .public) seq \(frame.seq, privacy: .public) (not increasing)")
            return
        }
        let message: WireMessage?
        do {
            message = try reader.read(frame)
        } catch {
            // The frame passed HMAC, so a resend would carry the same bytes: drop it, but say so.
            Self.log.error("dropped \(frame.type.rawValue, privacy: .public) seq \(frame.seq, privacy: .public): \(String(describing: error), privacy: .public)")
            return
        }
        guard let message else {
            // A piece of a chunked record: hold the ack below it until the record is whole.
            if ResumeTracker.isRingType(frame.type) { lock.withLock { _tracker.holdForChunk(before: seqBefore) } }
            return
        }
        if ResumeTracker.isRingType(frame.type) { lock.withLock { _tracker.releaseChunkHold() } }

        if ResumeTracker.isRingType(message.type) {
            return ringReceived(message)
        }
        switch message.type {
        case .heartbeat:
            guard let hb = try? Wire.decode(Wire.Heartbeat.self, from: message.body) else { return }
            lastHeartbeatAt = clock()
            mainLagMs = hb.mainLagMs
            updateAppState(hb.appState)
            sendRaw(.heartbeatAck, Wire.varintPayload(UInt64(bitPattern: hb.t)))
            onEvent?(.heartbeat(hb))
        case .appState:
            guard let s = try? Wire.decode(Wire.AppStateMessage.self, from: message.body) else { return }
            updateAppState(s.state)
            onEvent?(.appState(s.state))
        case .bye:
            // A signed `bye` whose body cannot be read is not proof the app stopped: treat it as
            // a protocol error, which re-dials, instead of a fatal `.stopped` (review LOW #10).
            guard let bye = try? Wire.decode(Wire.Bye.self, from: message.body) else {
                return finish(.protocolError("unreadable bye"))
            }
            finish(.byeReceived(bye.reason))
        case .helloAck, .pairResult, .hello, .pairRequest, .resume, .ack, .heartbeatAck:
            break
        default:
            onEvent?(.message(message))
        }
    }

    private func ringReceived(_ message: WireMessage) {
        let record: Record
        if let replay = message.replay {
            let fresh = lock.withLock { _tracker.acceptReplay(replay) }
            guard fresh else { return noteAccepted() } // already stored (EC-12: no duplicates)
            record = Record(type: message.type, body: message.body, sessionId: replay.originSessionId,
                            seq: replay.originSeq, isReplay: true)
        } else {
            guard let sid = tracker.currentSessionId else { return }
            record = Record(type: message.type, body: message.body, sessionId: sid, seq: message.seq, isReplay: false)
        }
        noteAccepted()
        onEvent?(.record(record))
    }

    private func updateAppState(_ state: Wire.AppState) {
        if state == .background, appState != .background { backgroundSince = clock() }
        if state != .background { backgroundSince = nil }
        appState = state
    }

    // MARK: Ack (§7.1)

    private func noteAccepted() {
        if let value = ackScheduler.record(seq: tracker.currentLastSeq, now: clock()) { sendAck(value) }
    }

    private func startAckTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + AckScheduler.interval, repeating: AckScheduler.interval, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, self.phase == .live else { return }
            if let value = self.ackScheduler.tick(now: self.clock()) { self.sendAck(value) }
        }
        timer.resume()
        ackTimer = timer
    }

    private func sendAck(_ value: UInt64) {
        sendRaw(.ack, Wire.varintPayload(value))
    }

    // MARK: Send

    @discardableResult
    private func sendFrame<T: Encodable>(_ type: WireType, _ value: T, seq: UInt64, key: SymmetricKey?) -> Bool {
        guard let payload = try? Wire.encode(value),
              let data = try? WireCodec.seal(type: type, seq: seq, payload: payload, link: config.link, key: key, sign: true)
        else { return false }
        ws.send(data)
        return true
    }

    private func sendRaw(_ type: WireType, _ payload: Data) {
        guard let data = try? WireCodec.seal(type: type, seq: outSeq.next(), payload: payload,
                                             link: config.link, key: sessionKey) else { return }
        ws.send(data)
    }

    // MARK: Close

    private func finish(_ cause: CloseCause) {
        if case .closed = phase { return }
        handshakeTimer?.cancel()
        handshakeTimer = nil
        ackTimer?.cancel()
        ackTimer = nil
        let wasLive = phase == .live
        setPhase(.closed(cause))

        if case .byeSent(let reason) = cause, let payload = try? Wire.encode(Wire.Bye(reason: reason)) {
            // §3.3: bad HMAC → bye{badHmac} + close. Before live: seq 0, K0; after: next seq, session key.
            let seq = wasLive ? outSeq.next() : 0
            let key = wasLive ? sessionKey : (pairKey ?? k0)
            if let data = try? WireCodec.seal(type: .bye, seq: seq, payload: payload, link: config.link, key: key, sign: true) {
                ws.send(data) { [ws] _ in ws.cancel() }
            } else {
                ws.cancel()
            }
        } else {
            ws.cancel()
        }
        onEvent?(.closed(cause))
    }

    private func setPhase(_ new: Phase) {
        lock.withLock { _phase = new }
    }
}
