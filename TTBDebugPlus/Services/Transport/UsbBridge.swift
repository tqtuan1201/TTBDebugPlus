//
//  UsbBridge.swift
//  DebugCore — 2-TECH_DESIGN.md §2.2: expose a usbmux pipe as a loopback TCP port
//
//  `UsbmuxClient.connect` hands back a raw byte pipe to the device port. The bridge
//  listens once on `127.0.0.1:0`, accepts exactly one connection (the `WSLink`) and
//  copies bytes both ways, so USB, Simulator and LAN all share the same `WSLink`.
//
//  Back-pressure: the device side is read only after the previous chunk was handed to
//  the local connection; the local side is read only after the previous chunk was
//  written to the pipe. No timers while data flows (AC-33).
//

import Foundation
import Network

/// State is confined to `queue`.
final class UsbBridge: @unchecked Sendable {
    enum BridgeError: Error, Equatable {
        case listenerFailed(String)
        case closed
    }

    enum CloseReason: Equatable, Sendable {
        /// The device side reached EOF (app closed the socket, app exited, cable out).
        case deviceClosed
        /// The local connection (`WSLink`) went away.
        case localClosed
        /// `close()` was called.
        case stopped
        /// Nobody dialled the bridge within `acceptTimeout`.
        case acceptTimeout
        case error(Int32)
    }

    static let chunkSize = 64 * 1024

    /// Called once, on the bridge queue.
    var onClose: ((CloseReason) -> Void)?

    private let queue: DispatchQueue
    private let pipe: FileHandle
    private let fd: Int32
    private let acceptTimeout: TimeInterval

    private var listener: NWListener?
    private var connection: NWConnection?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var readSuspended = false
    private var writeSuspended = true
    private var pendingWrite = Data()
    private var afterWrite: (() -> Void)?
    private var liveSources = 0
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var closed = false

    /// Takes ownership of `pipe`; it is closed when the bridge closes.
    init(pipe: FileHandle, acceptTimeout: TimeInterval = 5, queue: DispatchQueue = DispatchQueue(label: "ttb.usb-bridge")) {
        self.pipe = pipe
        self.fd = pipe.fileDescriptor
        self.acceptTimeout = acceptTimeout
        self.queue = queue
    }

    deinit {
        // Sources hold the queue, not self; make sure nothing outlives the bridge.
        guard !closed else { return }
        listener?.cancel()
        connection?.cancel()
        guard liveSources > 0 else { return pipe.closeFile() }
        // Releasing a suspended dispatch source traps (seen in the F1 soak): resume, then
        // cancel; the cancel handlers close the pipe.
        if let readSource { if readSuspended { readSource.resume() }; readSource.cancel() }
        if let writeSource { if writeSuspended { writeSource.resume() }; writeSource.cancel() }
    }

    /// Opens the loopback listener and returns its port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.openListener(continuation) }
        }
    }

    func close() {
        queue.async { self.finish(.stopped) }
    }

    // MARK: Listener

    private func openListener(_ continuation: CheckedContinuation<UInt16, Error>) {
        guard !closed else { return continuation.resume(throwing: BridgeError.closed) }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            return continuation.resume(throwing: BridgeError.listenerFailed("\(error)"))
        }
        self.listener = listener
        startContinuation = continuation
        listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + acceptTimeout) { [weak self] in
            guard let self, !self.closed, self.connection == nil else { return }
            self.finish(.acceptTimeout)
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue {
                startContinuation?.resume(returning: port)
                startContinuation = nil
            }
        case .failed(let error):
            startContinuation?.resume(throwing: BridgeError.listenerFailed("\(error)"))
            startContinuation = nil
            finish(.error(Self.posix(error)))
        default:
            break
        }
    }

    private func accept(_ conn: NWConnection) {
        guard !closed, connection == nil else { return conn.cancel() }
        connection = conn
        // One connection per bridge: a new link means a new usbmux Connect.
        listener?.cancel()
        listener = nil
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish(.localClosed)
            default: break
            }
        }
        conn.start(queue: queue)
        startPumps()
        receiveLocal()
    }

    // MARK: Device → local

    private func startPumps() {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { [weak self] in self?.readDevice() }
        let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        write.setEventHandler { [weak self] in self?.flush() }
        // The fd is closed only after both sources are cancelled.
        let pipe = self.pipe
        var remaining = 2
        let done = { remaining -= 1; if remaining == 0 { pipe.closeFile() } }
        read.setCancelHandler(handler: done)
        write.setCancelHandler(handler: done)
        liveSources = 2
        readSource = read
        writeSource = write
        read.resume() // write stays suspended until a write would block
    }

    private func readDevice() {
        guard !closed, let connection else { return }
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n > 0 {
            setRead(suspended: true)
            connection.send(content: Data(buffer[0 ..< n]), completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil { return self.finish(.localClosed) }
                self.setRead(suspended: false)
            })
        } else if n == 0 {
            finish(.deviceClosed)
        } else if errno != EAGAIN, errno != EINTR {
            finish(.error(errno))
        }
    }

    // MARK: Local → device

    private func receiveLocal() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.write(data) {
                    if isComplete { self.finish(.localClosed) } else { self.receiveLocal() }
                }
            } else if isComplete || error != nil {
                self.finish(.localClosed)
            } else {
                self.receiveLocal()
            }
        }
    }

    private func write(_ data: Data, then: @escaping () -> Void) {
        pendingWrite = data
        afterWrite = then
        flush()
    }

    private func flush() {
        while !closed, !pendingWrite.isEmpty {
            let n = pendingWrite.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                pendingWrite.removeFirst(n)
            } else if n < 0, errno == EAGAIN || errno == EINTR {
                setWrite(suspended: false) // wait until the pipe drains
                return
            } else {
                return finish(n == 0 ? .deviceClosed : .error(errno))
            }
        }
        guard !closed else { return }
        setWrite(suspended: true)
        let next = afterWrite
        afterWrite = nil
        next?()
    }

    // MARK: Teardown

    private func setRead(suspended: Bool) {
        guard let readSource, readSuspended != suspended else { return }
        readSuspended = suspended
        suspended ? readSource.suspend() : readSource.resume()
    }

    private func setWrite(suspended: Bool) {
        guard let writeSource, writeSuspended != suspended else { return }
        writeSuspended = suspended
        suspended ? writeSource.suspend() : writeSource.resume()
    }

    private func finish(_ reason: CloseReason) {
        guard !closed else { return }
        closed = true
        startContinuation?.resume(throwing: BridgeError.closed)
        startContinuation = nil
        listener?.cancel()
        listener = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        if liveSources == 0 {
            pipe.closeFile()
        } else {
            // A suspended source never runs its cancel handler: resume before cancelling.
            setRead(suspended: false)
            setWrite(suspended: false)
            readSource?.cancel()
            writeSource?.cancel()
        }
        readSource = nil
        writeSource = nil
        pendingWrite = Data()
        afterWrite = nil
        let callback = onClose
        onClose = nil
        callback?(reason)
    }

    static func posix(_ error: NWError) -> Int32 {
        if case .posix(let code) = error { return code.rawValue }
        return EIO
    }
}
