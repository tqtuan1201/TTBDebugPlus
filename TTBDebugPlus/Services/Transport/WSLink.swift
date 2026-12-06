//
//  WSLink.swift
//  DebugCore — 2-TECH_DESIGN.md §2, PROTOCOL.md §2.1: the Mac's WebSocket client
//
//  One `WSLink` = one WebSocket connection to the device listener (directly for the
//  Simulator/LAN, through `UsbBridge` for USB). Binary messages only; one message is one
//  envelope. Only the Mac pings (every second, WebSocket control frame); the device
//  answers with `autoReplyPing`. `pongAge` feeds `LivenessEvaluator` — a stale pong
//  never closes the link by itself (AC-11: a breakpoint shows Paused, not a reconnect).
//
//  Everything runs on `queue`: callbacks, send completions, the ping timer.
//

import Foundation
import Network

/// State is confined to `queue`; `state`, `pongAge` and `lastRTT` are lock-protected.
final class WSLink: @unchecked Sendable {
    struct Config: Sendable {
        var pingInterval: TimeInterval = 1
        /// Time allowed from `start()` to an open WebSocket.
        var connectTimeout: TimeInterval = 3
        var maximumMessageSize = 17 * 1024 * 1024
        var keepalive = true
    }

    enum CloseReason: Equatable, Sendable {
        /// `cancel()` was called.
        case cancelled
        /// The device sent a WebSocket close frame or EOF.
        case peerClosed
        case connectTimeout
        /// Transport error; `posix` is set when the error was a POSIX code.
        case failed(posix: Int32?)

        /// Best guess for `LivenessInput.failureReason`.
        var disconnectHint: DisconnectReason? {
            switch self {
            case .peerClosed: return .appExited
            case .failed(let posix?) where posix == ECONNRESET || posix == ECONNREFUSED: return .appExited
            case .connectTimeout, .failed: return .noResponse
            case .cancelled: return nil
            }
        }
    }

    enum State: Equatable, Sendable {
        case idle
        case connecting
        case ready
        case closed(CloseReason)
    }

    enum SendError: Error, Equatable {
        case notReady
        case transport(String)
    }

    var onState: ((State) -> Void)?
    var onMessage: ((Data) -> Void)?

    let endpoint: NWEndpoint
    let queue: DispatchQueue
    /// Sent first, in order, as soon as the socket opens and before `.ready` is reported
    /// (relay: the clear-text `relayHello`, PROTOCOL §8).
    let preamble: [Data]
    private let config: Config
    private let clock: () -> TimeInterval

    private var connection: NWConnection?
    private var pingTimer: DispatchSourceTimer?
    private let lock = NSLock()
    private var _state: State = .idle
    private var _lastPong: TimeInterval = 0
    private var _lastRTT: TimeInterval?

    init(endpoint: NWEndpoint, config: Config = Config(), queue: DispatchQueue = DispatchQueue(label: "ttb.wslink"),
         preamble: [Data] = [],
         clock: @escaping () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }) {
        self.endpoint = endpoint
        self.preamble = preamble
        self.config = config
        self.queue = queue
        self.clock = clock
    }

    /// `ws://127.0.0.1:<port>/` — USB (bridge port) and Simulator.
    convenience init(loopbackPort port: UInt16, config: Config = Config(), queue: DispatchQueue = DispatchQueue(label: "ttb.wslink")) {
        self.init(endpoint: .url(URL(string: "ws://127.0.0.1:\(port)/")!), config: config, queue: queue)
    }

    var state: State { lock.withLock { _state } }

    /// Seconds since the last pong (or since the link opened). 0 before `.ready`.
    var pongAge: TimeInterval {
        lock.withLock { _state == .ready ? max(0, clock() - _lastPong) : 0 }
    }

    /// Round trip of the most recent answered ping.
    var lastRTT: TimeInterval? { lock.withLock { _lastRTT } }

    func start() {
        queue.async { self.open() }
    }

    func cancel() {
        queue.async { self.close(.cancelled) }
    }

    /// Sends one binary message. `completion` runs on `queue` once the bytes were handed
    /// to the kernel (`SendScheduler` counts bytes in flight until then).
    func send(_ data: Data, completion: ((SendError?) -> Void)? = nil) {
        queue.async {
            guard self.state == .ready, let connection = self.connection else {
                completion?(.notReady)
                return
            }
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            let context = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                completion?(error.map { .transport("\($0)") })
            })
        }
    }

    // MARK: Connection

    /// `wss://` (a relay behind TLS).
    private var isSecure: Bool {
        if case .url(let url) = endpoint { return url.scheme?.lowercased() == "wss" }
        return false
    }

    private func open() {
        guard state == .idle else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        if config.keepalive {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 2
            tcp.keepaliveInterval = 1
            tcp.keepaliveCount = 3
        }
        let params = NWParameters(tls: isSecure ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = false // the device never pings (PROTOCOL §2.1)
        ws.maximumMessageSize = config.maximumMessageSize
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let connection = NWConnection(to: endpoint, using: params)
        self.connection = connection
        setState(.connecting)
        connection.stateUpdateHandler = { [weak self] state in self?.connectionChanged(state) }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + config.connectTimeout) { [weak self] in
            guard let self, self.state == .connecting else { return }
            self.close(.connectTimeout)
        }
    }

    private func connectionChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            guard self.state == .connecting else { return }
            lock.withLock { _lastPong = clock() }
            if let connection {
                for data in preamble {
                    let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                    let context = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
                    connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
                }
            }
            setState(.ready)
            receive()
            startPinging()
        case .waiting(let error), .failed(let error):
            // A refused loopback port parks in `.waiting`; for us that is a failure.
            close(Self.reason(error))
        case .cancelled:
            close(.cancelled)
        default:
            break
        }
    }

    private func receive() {
        connection?.receiveMessage { [weak self] content, context, _, error in
            guard let self, self.state == .ready else { return }
            if let error { return self.close(Self.reason(error)) }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .binary?:
                if let content { self.onMessage?(content) }
            case .close?:
                return self.close(.peerClosed)
            default:
                // text / pong / unknown: ignored. A nil context with no data is EOF.
                if context == nil, content == nil { return self.close(.peerClosed) }
            }
            self.receive()
        }
    }

    // MARK: Ping

    private func startPinging() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + config.pingInterval, repeating: config.pingInterval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.ping() }
        timer.resume()
        pingTimer = timer
    }

    private func ping() {
        guard state == .ready, let connection else { return }
        let sentAt = clock()
        let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
        meta.setPongHandler(queue) { [weak self] error in
            guard let self, error == nil else { return }
            self.lock.withLock {
                let now = self.clock()
                self._lastPong = max(self._lastPong, now)
                self._lastRTT = now - sentAt
            }
        }
        let context = NWConnection.ContentContext(identifier: "ping", metadata: [meta])
        connection.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: State

    private func close(_ reason: CloseReason) {
        if case .closed = state { return }
        pingTimer?.cancel()
        pingTimer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        setState(.closed(reason))
    }

    private func setState(_ new: State) {
        lock.withLock { _state = new }
        onState?(new)
    }

    static func reason(_ error: NWError) -> CloseReason {
        if case .posix(let code) = error { return .failed(posix: code.rawValue) }
        return .failed(posix: nil)
    }
}
