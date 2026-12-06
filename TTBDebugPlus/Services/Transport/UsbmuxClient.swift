//
//  UsbmuxClient.swift
//  DebugCore — 2-TECH_DESIGN.md §2.2: talks to /var/run/usbmuxd (AC-4, EC-1, EC-9)
//
//  - One long-lived `Listen` socket read by `DispatchSourceRead`: no timer while healthy (AC-33).
//  - `Attached` / `Detached` / `Paired` for USB devices only; network-paired devices are ignored.
//  - When usbmuxd goes away the client reports every device as detached and reopens `Listen`
//    with backoff (EC-9). The retry is a one-shot `asyncAfter`, gone once `Listen` succeeds.
//  - `connect` opens a fresh socket per tunnel; after `Result 0` that socket is a raw byte
//    pipe to the device port, handed over as a `FileHandle`.
//

import Darwin
import Foundation

final class UsbmuxClient {
    struct Config {
        var socketPath = "/var/run/usbmuxd"
        /// Delay before reopening `Listen`, indexed by attempt; the last value repeats.
        var backoff: [TimeInterval] = [0.5, 1, 2, 4, 8]
        /// How long a one-shot request (Connect, ReadPairRecord) waits for its reply.
        var requestTimeout: TimeInterval = 2
    }

    enum Event: Equatable {
        case attached(Usbmux.Device)
        case detached(Usbmux.Device)
        /// The user tapped Trust on a device already attached (EC-1: a good moment to retry).
        case paired(Usbmux.Device)
    }

    enum Status: Equatable {
        case stopped
        case connecting
        case listening
        case reconnecting(attempt: Int)
    }

    enum ConnectError: Error, Equatable {
        /// Nothing listens on that port (the app is not running, or uses another port).
        case refused
        /// The device has no pair record: it is locked or the user has not tapped Trust (EC-1).
        case untrusted
        /// usbmuxd no longer knows the device (unplugged).
        case badDevice
        /// The socket to usbmuxd could not be opened.
        case daemonUnavailable(errno: Int32)
        case timeout
        case protocolError(String)
    }

    let config: Config
    var onEvent: ((Event) -> Void)?
    var onStatus: ((Status) -> Void)?

    private let queue = DispatchQueue(label: "TTBDebugPlus.usbmux")
    private let callbackQueue: DispatchQueue
    private var running = false
    /// Bumped on every stop/teardown so a stale retry or source never touches the new state.
    private var generation = 0
    private var attempt = 0
    private var source: DispatchSourceRead?
    private var reader = Usbmux.FrameReader()
    private var devices: [Int: Usbmux.Device] = [:]
    private var status: Status = .stopped

    init(config: Config = Config(), callbackQueue: DispatchQueue = .main) {
        self.config = config
        self.callbackQueue = callbackQueue
    }

    deinit {
        source?.cancel()
    }

    var currentStatus: Status { queue.sync { status } }
    var attachedDevices: [Usbmux.Device] { queue.sync { devices.values.sorted { $0.id < $1.id } } }

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.attempt = 0
            self.openListen()
        }
    }

    func stop() {
        queue.async {
            guard self.running else { return }
            self.running = false
            self.teardown()
            self.setStatus(.stopped)
        }
    }

    // MARK: Listen

    private func openListen() {
        guard running else { return }
        setStatus(.connecting)
        let fd: Int32
        do {
            fd = try UnixSocket.connect(path: config.socketPath)
            try UnixSocket.writeAll(fd, Usbmux.listen(tag: 1))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        } catch {
            scheduleRetry()
            return
        }
        reader = Usbmux.FrameReader()
        let generation = self.generation
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable(fd: fd, generation: generation) }
        source.setCancelHandler { Darwin.close(fd) }
        self.source = source
        source.resume()
    }

    private func readAvailable(fd: Int32, generation: Int) {
        guard generation == self.generation else { return }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                do {
                    for (_, reply) in try reader.append(Data(chunk[0 ..< n])) { handle(reply) }
                } catch {
                    lostDaemon()
                    return
                }
                guard generation == self.generation else { return }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
            lostDaemon() // EOF or hard error: usbmuxd restarted (EC-9)
            return
        }
    }

    private func handle(_ reply: Usbmux.Reply) {
        switch reply {
        case .result(.ok):
            attempt = 0
            setStatus(.listening)
        case .result:
            lostDaemon()
        case .attached(let device):
            guard device.isUSB, devices[device.id] != device else { return }
            devices[device.id] = device
            emit(.attached(device))
        case .detached(let id):
            guard let device = devices.removeValue(forKey: id) else { return }
            emit(.detached(device))
        case .paired(let id):
            guard let device = devices[id] else { return }
            emit(.paired(device))
        case .pairRecord, .deviceList, .unknown:
            break
        }
    }

    private func lostDaemon() {
        teardown()
        scheduleRetry()
    }

    /// Closes `Listen` and reports every known device as gone: without usbmuxd no tunnel survives.
    private func teardown() {
        generation += 1
        source?.cancel()
        source = nil
        let gone = devices.values.sorted { $0.id < $1.id }
        devices.removeAll()
        gone.forEach { emit(.detached($0)) }
    }

    private func scheduleRetry() {
        guard running, !config.backoff.isEmpty else { return }
        attempt += 1
        let delay = config.backoff[min(attempt - 1, config.backoff.count - 1)]
        setStatus(.reconnecting(attempt: attempt))
        let generation = self.generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, generation == self.generation else { return }
            self.openListen()
        }
    }

    private func setStatus(_ new: Status) {
        guard new != status else { return }
        status = new
        callbackQueue.async { [weak self] in self?.onStatus?(new) }
    }

    private func emit(_ event: Event) {
        callbackQueue.async { [weak self] in self?.onEvent?(event) }
    }

    // MARK: One-shot requests

    /// Opens a tunnel to `port` on the device. The returned handle owns the socket.
    func connect(deviceID: Int, port: UInt16) async throws -> FileHandle {
        let path = config.socketPath, timeout = config.requestTimeout
        return try await Self.blocking {
            try Self.openTunnel(path: path, deviceID: deviceID, port: port, timeout: timeout)
        }
    }

    /// Tries each port in turn (EC-3: the app may sit anywhere in 47810…47825).
    /// When nothing answers, a missing pair record turns "refused" into `.untrusted` (EC-1).
    func connectFirst(_ device: Usbmux.Device, ports: ClosedRange<UInt16>) async throws -> (port: UInt16, handle: FileHandle) {
        var last = ConnectError.refused
        for port in ports {
            do {
                return (port, try await connect(deviceID: device.id, port: port))
            } catch ConnectError.refused {
                continue
            } catch let error as ConnectError {
                last = error
                break
            }
        }
        if case .daemonUnavailable = last { throw last }
        if try await hasPairRecord(udid: device.udid) == false { throw ConnectError.untrusted }
        throw last
    }

    func hasPairRecord(udid: String) async throws -> Bool {
        let path = config.socketPath, timeout = config.requestTimeout
        return try await Self.blocking {
            let fd = try UnixSocket.connect(path: path)
            defer { Darwin.close(fd) }
            try UnixSocket.setReceiveTimeout(fd, timeout)
            try UnixSocket.writeAll(fd, Usbmux.readPairRecord(udid: udid, tag: 1))
            switch try UnixSocket.readMessage(fd) {
            case .pairRecord(let data): return !data.isEmpty
            case .result(.ok): return true
            case .result: return false
            case let other: throw ConnectError.protocolError("ReadPairRecord: \(other)")
            }
        }
    }

    private static func openTunnel(path: String, deviceID: Int, port: UInt16, timeout: TimeInterval) throws -> FileHandle {
        let fd = try UnixSocket.connect(path: path)
        do {
            try UnixSocket.setReceiveTimeout(fd, timeout)
            try UnixSocket.writeAll(fd, Usbmux.connect(deviceID: deviceID, port: port, tag: 1))
            switch try UnixSocket.readMessage(fd) {
            case .result(.ok):
                try UnixSocket.setReceiveTimeout(fd, 0) // from here on it is the app's byte stream
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            case .result(.connectionRefused): throw ConnectError.refused
            case .result(.badDevice): throw ConnectError.badDevice
            case let other: throw ConnectError.protocolError("Connect: \(other)")
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func blocking<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// Minimal blocking helpers over an `AF_UNIX` stream socket.
enum UnixSocket {
    typealias Failure = UsbmuxClient.ConnectError

    static func connect(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.daemonUnavailable(errno: errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = try address(path)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Failure.daemonUnavailable(errno: code)
        }
        return fd
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw Failure.daemonUnavailable(errno: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Failure.daemonUnavailable(errno: errno) }
                offset += n
            }
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < count {
                let n = Darwin.read(fd, raw.baseAddress! + offset, count - offset)
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { throw Failure.timeout }
                guard n > 0 else { throw Failure.protocolError("usbmuxd closed the socket") }
                offset += n
            }
        }
        return data
    }

    /// Reads exactly one message, never past it: after a `Connect` reply the next byte is the app's.
    static func readMessage(_ fd: Int32) throws -> Usbmux.Reply {
        do {
            let header = try Usbmux.decodeHeader(readExactly(fd, Usbmux.headerSize))
            return try Usbmux.decodeBody(readExactly(fd, Int(header.length) - Usbmux.headerSize))
        } catch let error as Usbmux.DecodeError {
            throw Failure.protocolError("\(error)")
        }
    }

    static func setReceiveTimeout(_ fd: Int32, _ seconds: TimeInterval) throws {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw Failure.daemonUnavailable(errno: errno)
        }
    }
}
