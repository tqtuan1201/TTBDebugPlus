//
//  TransportTestSupport.swift
//  DebugCoreTests — loopback WebSocket echo server + fd helpers for C2 transport tests
//

import Foundation
import Network
import XCTest

/// A loopback WebSocket server standing in for the device listener: echoes binary
/// messages. `autoReplyPing = false` simulates a device frozen at a breakpoint
/// (TCP stays up, no pongs).
final class WSEchoServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ws-echo-server")
    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var _received = 0
    private var echo: Bool

    var received: Int { lock.withLock { _received } }

    init(autoReplyPing: Bool = true, echo: Bool = true) throws {
        self.echo = echo
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        ws.maximumMessageSize = 17 * 1024 * 1024
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    /// Starts listening and returns the port.
    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            self.lock.withLock { self.connections.append(conn) }
            conn.start(queue: self.queue)
            self.receive(conn)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port?.rawValue else {
            throw XCTSkip("loopback listener did not start")
        }
        return port
    }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self, error == nil else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .binary, let content {
                self.lock.withLock { self._received += 1 }
                if self.echo {
                    let out = NWConnection.ContentContext(identifier: "echo", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
                    conn.send(content: content, contentContext: out, isComplete: true, completion: .idempotent)
                }
            }
            if context == nil, content == nil { return }
            self.receive(conn)
        }
    }

    /// Sends a WebSocket close frame on every connection, then cancels them.
    func closeAll() {
        let conns = lock.withLock { connections }
        for conn in conns {
            let meta = NWProtocolWebSocket.Metadata(opcode: .close)
            meta.closeCode = .protocolCode(.normalClosure)
            let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
            conn.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    /// Tears the TCP connections down without a close frame (app killed).
    func resetAll() {
        lock.withLock { connections }.forEach { $0.forceCancel() }
    }

    func stop() {
        resetAll()
        listener.cancel()
    }
}

enum FD {
    /// A connected AF_UNIX stream pair: `[0]` plays the device, `[1]` goes to the bridge.
    static func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno)!) }
        var on: Int32 = 1
        for fd in fds { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) }
        return (fds[0], fds[1])
    }

    /// Blocking TCP connect to `127.0.0.1:port`.
    static func connectLoopback(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else { close(fd); throw POSIXError(.init(rawValue: errno)!) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { if n < 0, errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }

    /// Reads exactly `count` bytes (nil on EOF/error first).
    static func read(_ fd: Int32, count: Int) -> Data? {
        var out = Data(capacity: count)
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < count {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, count - out.count)) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return nil }
            out.append(contentsOf: buf[0 ..< n])
        }
        return out
    }

    /// Copies bytes between two blocking fds on two threads; closes both when either ends.
    static func splice(_ a: Int32, _ b: Int32) {
        let once = NSLock()
        var closed = false
        func shut() { once.withLock { if !closed { closed = true; shutdown(a, SHUT_RDWR); shutdown(b, SHUT_RDWR) } } }
        for (from, to) in [(a, b), (b, a)] {
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let n = buf.withUnsafeMutableBytes { Darwin.read(from, $0.baseAddress, $0.count) }
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 || !writeAll(to, Data(buf[0 ..< n])) { break }
                }
                shut()
            }
        }
    }
}

extension XCTestCase {
    /// Polls `condition` off the main thread's run loop until true or `timeout`.
    func eventually(_ what: String, timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line,
                    _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    static func payload(_ size: Int, seed: UInt8) -> Data {
        Data((0 ..< size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }
}
