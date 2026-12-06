//
//  RelayHub.swift
//  DebugCore — PROTOCOL.md §8; 2-TECH_DESIGN.md §2.5: the relay host that runs inside TTBDebugPlus
//
//  A WebSocket server that pairs one `device` socket with one `mac` socket per room and then
//  forwards their binary messages verbatim, both ways. It never knows the pairing secret:
//  the room is `SessionCrypto.relayRoom(pairingSecret:)` and every frame after `helloAck`
//  carries the end-to-end HMAC (§6.3), so the hub can neither read nor forge a session.
//
//  Per socket:
//    1. The first message must be an unsigned `relayHello` (type 0x50, seq 0) with a valid
//       role and a 32-char lowercase hex room, within `helloTimeout` — else the socket closes.
//    2. It waits in its room, FIFO per role. Messages it sends while waiting (the Mac sends
//       `hello` right after `relayHello`) are buffered up to `maxBufferedBytes`.
//    3. Matched → the buffers are flushed to the peer, then every message is forwarded as is.
//       The hub never parses a byte after the `relayHello`.
//    4. Either side closes → the other side is closed too.
//
//  The device keeps exactly one waiting socket per room (§8); a second Mac socket (media
//  channel, reconnect) is matched with the device's next waiting socket. When a room holds
//  more than `maxWaitingPerRole` waiting sockets of one role, the oldest is closed.
//
//  WebSocket pings are answered by the hub itself, so a Mac's `pongAge` measures the Mac ↔ relay
//  hop; the device's liveness through the relay comes from its `heartbeat`s (§9).
//
//  Everything runs on `queue`. This file replaces the old `Services/Relay/RelayServer.swift`
//  (removed in D3 with the old UI).
//

import Foundation
import Network

final class RelayHub: @unchecked Sendable {
    /// Port of the old relay, kept so existing team setups keep working.
    static let defaultPort: UInt16 = 51820

    struct Config: Sendable {
        /// Time a new socket has to send its `relayHello`.
        var helloTimeout: TimeInterval = 5
        /// Bytes a waiting socket may send before it is matched.
        var maxBufferedBytes = 1024 * 1024
        /// Waiting sockets per (room, role); past it the oldest is closed.
        var maxWaitingPerRole = 4
        /// Open sockets in total (waiting + paired + not yet identified).
        var maxConnections = 256
        /// Per WebSocket message (a full wire envelope, §11).
        var maximumMessageSize = 17 * 1024 * 1024
        /// Listen on 127.0.0.1 only (tests; a Mac that relays only for itself).
        var loopbackOnly = false
    }

    struct Status: Equatable, Sendable {
        var port: UInt16?
        var rooms = 0
        var waitingDevices = 0
        var waitingMacs = 0
        var pairs = 0
        /// Bytes forwarded between paired sockets since `start()`.
        var forwardedBytes: UInt64 = 0
        /// Sockets closed for a bad or late `relayHello`, a full buffer or the connection cap.
        var rejected = 0
    }

    enum StartError: Error, Equatable {
        case invalidPort
        case listener(String)
    }

    /// Every status change, on `queue`.
    var onStatus: ((Status) -> Void)?

    let queue: DispatchQueue
    let config: Config

    private final class Socket {
        enum Phase {
            case hello
            case waiting(room: String, role: Wire.RelayHello.Role)
            case paired
            case closed
        }

        let nw: NWConnection
        var phase: Phase = .hello
        weak var peer: Socket?
        var buffered: [Data] = []
        var bufferedBytes = 0
        var helloTimer: DispatchWorkItem?

        init(_ nw: NWConnection) { self.nw = nw }
    }

    private struct Room {
        var devices: [Socket] = []
        var macs: [Socket] = []
        var isEmpty: Bool { devices.isEmpty && macs.isEmpty }
    }

    private var listener: NWListener?
    private var sockets: [ObjectIdentifier: Socket] = [:]
    private var rooms: [String: Room] = [:]
    private var _status = Status()
    private let lock = NSLock()
    private var snapshot = Status()

    init(config: Config = Config(), queue: DispatchQueue = DispatchQueue(label: "ttb.relayhub")) {
        self.config = config
        self.queue = queue
    }

    /// Thread-safe copy of the last status.
    var status: Status { lock.withLock { snapshot } }

    // MARK: Lifecycle

    /// Starts listening; `port == 0` picks a free port. Returns the bound port.
    @discardableResult
    func start(port: UInt16 = RelayHub.defaultPort, timeout: TimeInterval = 3) throws -> UInt16 {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = config.maximumMessageSize
        let params = NWParameters(tls: nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw StartError.invalidPort }
        if config.loopbackOnly {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        }

        let l: NWListener
        do {
            l = config.loopbackOnly ? try NWListener(using: params) : try NWListener(using: params, on: nwPort)
        } catch {
            throw StartError.listener("\(error)")
        }
        let ready = DispatchSemaphore(value: 0)
        let failure = LockedBox<String?>(nil)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e), .waiting(let e):
                failure.value = "\(e)"
                ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        l.start(queue: queue)
        guard ready.wait(timeout: .now() + timeout) == .success, failure.value == nil, let bound = l.port?.rawValue else {
            l.cancel()
            throw StartError.listener(failure.value ?? "timeout")
        }
        queue.sync {
            listener = l
            update { $0 = Status(); $0.port = bound }
        }
        return bound
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for s in sockets.values { close(s, notifyPeer: false) }
            sockets = [:]
            rooms = [:]
            update { $0.port = nil }
        }
    }

    // MARK: Accept

    private func accept(_ nw: NWConnection) {
        guard sockets.count < config.maxConnections else {
            nw.forceCancel()
            update { $0.rejected += 1 }
            return
        }
        let s = Socket(nw)
        sockets[ObjectIdentifier(s)] = s
        nw.stateUpdateHandler = { [weak self, weak s] state in
            guard let self, let s else { return }
            switch state {
            case .failed, .cancelled: self.close(s)
            default: break
            }
        }
        let timer = DispatchWorkItem { [weak self, weak s] in
            guard let self, let s, case .hello = s.phase else { return }
            self.reject(s)
        }
        s.helloTimer = timer
        queue.asyncAfter(deadline: .now() + config.helloTimeout, execute: timer)
        nw.start(queue: queue)
        receive(s)
    }

    private func receive(_ s: Socket) {
        s.nw.receiveMessage { [weak self, weak s] content, context, _, error in
            guard let self, let s else { return }
            if case .closed = s.phase { return }
            if error != nil { return self.close(s) }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .binary?:
                if let content { self.message(content, from: s) }
            case .close?:
                return self.close(s)
            case .text?:
                return self.reject(s) // the wire is binary only (§2)
            default:
                if context == nil, content == nil { return self.close(s) }
            }
            if case .closed = s.phase { return }
            self.receive(s)
        }
    }

    private func message(_ data: Data, from s: Socket) {
        switch s.phase {
        case .hello:
            guard let hello = Self.parseRelayHello(data) else { return reject(s) }
            s.helloTimer?.cancel()
            s.helloTimer = nil
            join(s, room: hello.room, role: hello.role)
        case .waiting:
            s.bufferedBytes += data.count
            guard s.bufferedBytes <= config.maxBufferedBytes else { return reject(s) }
            s.buffered.append(data)
        case .paired:
            guard let peer = s.peer else { return close(s) }
            write(data, to: peer)
            update { $0.forwardedBytes &+= UInt64(data.count) }
        case .closed:
            break
        }
    }

    /// §8: unsigned `relayHello`, seq 0, `{role, room}` with a 32-char lowercase hex room.
    static func parseRelayHello(_ data: Data) -> Wire.RelayHello? {
        guard let frame = try? WireCodec.parse(data), frame.type == .relayHello, frame.seq == 0,
              (try? WireCodec.verify(frame, link: .relay, key: nil)) != nil else { return nil }
        var reader = WireReader()
        guard let message = try? reader.read(frame),
              let hello = try? Wire.decode(Wire.RelayHello.self, from: message.body),
              isRoom(hello.room) else { return nil }
        return hello
    }

    /// The clear-text first frame each side sends to the relay (§8).
    static func helloFrame(role: Wire.RelayHello.Role, room: String) throws -> Data {
        try WireCodec.seal(type: .relayHello, seq: 0, payload: Wire.encode(Wire.RelayHello(role: role, room: room)),
                           link: .relay, key: nil, sign: false)
    }

    /// §8: only `ws` / `wss` relay URLs.
    static func isRelayURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.host?.isEmpty == false else { return false }
        return scheme == "ws" || scheme == "wss"
    }

    static func isRoom(_ room: String) -> Bool {
        room.utf8.count == 32 && room.utf8.allSatisfy { (0x30 ... 0x39).contains($0) || (0x61 ... 0x66).contains($0) }
    }

    // MARK: Rooms

    private func join(_ s: Socket, room: String, role: Wire.RelayHello.Role) {
        var r = rooms[room] ?? Room()
        let opposite = role == .device ? r.macs : r.devices
        if let peer = opposite.first {
            if role == .device { r.macs.removeFirst() } else { r.devices.removeFirst() }
            rooms[room] = r.isEmpty ? nil : r
            pair(s, with: peer)
            return
        }
        s.phase = .waiting(room: room, role: role)
        var evicted: Socket?
        if role == .device {
            r.devices.append(s)
            if r.devices.count > config.maxWaitingPerRole { evicted = r.devices.removeFirst() }
        } else {
            r.macs.append(s)
            if r.macs.count > config.maxWaitingPerRole { evicted = r.macs.removeFirst() }
        }
        rooms[room] = r
        if let evicted { close(evicted) } else { publishCounts() }
    }

    private func pair(_ s: Socket, with peer: Socket) {
        s.phase = .paired
        peer.phase = .paired
        s.peer = peer
        peer.peer = s
        for (from, to) in [(s, peer), (peer, s)] {
            for data in from.buffered {
                write(data, to: to)
                update { $0.forwardedBytes &+= UInt64(data.count) }
            }
            from.buffered = []
            from.bufferedBytes = 0
        }
        publishCounts()
    }

    private func leaveRoom(_ s: Socket) {
        guard case .waiting(let room, let role) = s.phase, var r = rooms[room] else { return }
        if role == .device { r.devices.removeAll { $0 === s } } else { r.macs.removeAll { $0 === s } }
        rooms[room] = r.isEmpty ? nil : r
    }

    // MARK: Send / close

    private func write(_ data: Data, to s: Socket) {
        guard case .paired = s.phase else { return }
        let ctx = NWConnection.ContentContext(identifier: "bin", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        s.nw.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self, weak s] error in
            guard error != nil, let self, let s else { return }
            self.close(s)
        })
    }

    private func reject(_ s: Socket) {
        update { $0.rejected += 1 }
        close(s)
    }

    /// Closes `s` with a WebSocket close (1000) and, when paired, its peer too.
    private func close(_ s: Socket, notifyPeer: Bool = true) {
        if case .closed = s.phase { return }
        leaveRoom(s)
        s.phase = .closed
        s.helloTimer?.cancel()
        s.helloTimer = nil
        s.buffered = []
        sockets.removeValue(forKey: ObjectIdentifier(s))
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        let nw = s.nw
        nw.stateUpdateHandler = nil
        nw.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in nw.cancel() })
        queue.asyncAfter(deadline: .now() + 1) { nw.forceCancel() }
        let peer = s.peer
        s.peer = nil
        if notifyPeer, let peer {
            peer.peer = nil
            close(peer)
        }
        publishCounts()
    }

    // MARK: Status

    private func publishCounts() {
        update { st in
            st.rooms = rooms.count
            st.waitingDevices = rooms.values.reduce(0) { $0 + $1.devices.count }
            st.waitingMacs = rooms.values.reduce(0) { $0 + $1.macs.count }
            st.pairs = sockets.values.filter { if case .paired = $0.phase { return true } else { return false } }.count / 2
        }
    }

    private func update(_ change: (inout Status) -> Void) {
        let before = _status
        change(&_status)
        guard _status != before else { return }
        let now = _status
        lock.withLock { snapshot = now }
        onStatus?(now)
    }
}

/// A tiny lock-protected box (listener start handshake).
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
