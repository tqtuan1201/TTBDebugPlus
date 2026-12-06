//
//  UsbmuxClientTests.swift
//  DebugCoreTests — UsbmuxClient against a fake usbmuxd on a temp unix socket (AC-4, EC-1, EC-9)
//

import Darwin
import XCTest
@testable import DebugCore

/// A scripted usbmuxd: answers Listen / Connect / ReadPairRecord, echoes bytes on an accepted tunnel.
final class FakeUsbmuxd {
    let path: String
    var devices: [[String: Any]] = []
    /// (deviceID, port in host order) → usbmuxd result number.
    var connectResult: (Int, UInt16) -> Int = { _, _ in 0 }
    var pairRecords: Set<String> = []
    /// Takes over the raw pipe after `Result 0` (default: echo). Owns `fd`.
    var connectHandler: ((Int32) -> Void)?

    private let lock = NSLock()
    private var server: DispatchSourceRead?
    private var listeners: [Int32] = []
    private var _listenCount = 0
    private var _connectPorts: [UInt16] = []
    private let work = DispatchQueue(label: "fake-usbmuxd", attributes: .concurrent)

    var listenCount: Int { lock.withLock { _listenCount } }
    var connectPorts: [UInt16] { lock.withLock { _connectPorts } }

    init() {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("um-\(UUID().uuidString.prefix(8)).sock").path
    }

    deinit { stop() }

    func start() throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try UnixSocket.address(path)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw NSError(domain: "fake", code: Int(errno)) }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: work)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            self?.work.async { self?.serve(client) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        server = source
    }

    func stop() {
        server?.cancel()
        server = nil
        dropListeners()
        unlink(path)
    }

    /// usbmuxd restarting: every Listen socket sees EOF.
    func dropListeners() {
        lock.withLock {
            listeners.forEach { close($0) }
            listeners.removeAll()
        }
    }

    func push(_ dict: [String: Any]) {
        let data = Usbmux.encode(dict, tag: 0)
        lock.withLock { listeners.forEach { try? UnixSocket.writeAll($0, data) } }
    }

    static func attached(_ id: Int, udid: String, type: String = "USB") -> [String: Any] {
        ["MessageType": "Attached", "DeviceID": id,
         "Properties": ["ConnectionType": type, "DeviceID": id, "SerialNumber": udid]]
    }

    private func serve(_ fd: Int32) {
        guard let header = try? Usbmux.decodeHeader(UnixSocket.readExactly(fd, 16)),
              let body = try? UnixSocket.readExactly(fd, Int(header.length) - 16),
              let dict = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            close(fd)
            return
        }
        func reply(_ d: [String: Any]) { try? UnixSocket.writeAll(fd, Usbmux.encode(d, tag: header.tag)) }

        switch dict["MessageType"] as? String {
        case "Listen":
            lock.withLock {
                _listenCount += 1
                listeners.append(fd)
            }
            reply(["MessageType": "Result", "Number": 0])
            devices.forEach(reply)
        case "Connect":
            let port = Usbmux.hostPort(dict["PortNumber"] as? Int ?? 0)
            lock.withLock { _connectPorts.append(port) }
            let result = connectResult(dict["DeviceID"] as? Int ?? -1, port)
            reply(["MessageType": "Result", "Number": result])
            guard result == 0 else { close(fd); return }
            if let connectHandler { return connectHandler(fd) }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true { // echo until the client closes
                let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                guard n > 0 else { break }
                try? UnixSocket.writeAll(fd, Data(buf[0 ..< n]))
            }
            close(fd)
        case "ReadPairRecord":
            if pairRecords.contains(dict["PairRecordID"] as? String ?? "") {
                reply(["PairRecordData": Data([0x62, 0x70])])
            } else {
                reply(["MessageType": "Result", "Number": 2])
            }
            close(fd)
        default:
            reply(["MessageType": "Result", "Number": 1])
            close(fd)
        }
    }
}

final class UsbmuxClientTests: XCTestCase {
    private var daemon: FakeUsbmuxd!
    private var client: UsbmuxClient!
    private let callbacks = DispatchQueue(label: "usbmux-tests")
    private let lock = NSLock()
    private var events: [UsbmuxClient.Event] = []
    private var statuses: [UsbmuxClient.Status] = []

    private let phone = Usbmux.Device(id: 3, udid: "00008101-AAA", connectionType: "USB", productId: nil)

    override func setUp() {
        daemon = FakeUsbmuxd()
        daemon.devices = [FakeUsbmuxd.attached(3, udid: "00008101-AAA"),
                          FakeUsbmuxd.attached(7, udid: "WIFI-ONLY", type: "Network")]
        var config = UsbmuxClient.Config()
        config.socketPath = daemon.path
        config.backoff = [0.05, 0.1]
        config.requestTimeout = 1
        client = UsbmuxClient(config: config, callbackQueue: callbacks)
        client.onEvent = { [unowned self] e in lock.withLock { events.append(e) } }
        client.onStatus = { [unowned self] s in lock.withLock { statuses.append(s) } }
    }

    override func tearDown() {
        client.stop()
        daemon.stop()
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if lock.withLock(condition) { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testListenReportsOnlyUSBDevicesAndDetach() throws {
        try daemon.start()
        client.start()
        waitUntil("attached") { events == [.attached(phone)] && statuses.last == .listening }
        XCTAssertEqual(client.attachedDevices, [phone], "the Network device is ignored")

        daemon.push(["MessageType": "Paired", "DeviceID": 3])
        daemon.push(["MessageType": "Detached", "DeviceID": 7]) // unknown id: ignored
        daemon.push(["MessageType": "Detached", "DeviceID": 3])
        waitUntil("detached") { events == [.attached(phone), .paired(phone), .detached(phone)] }
        XCTAssertTrue(client.attachedDevices.isEmpty)
    }

    func testConnectReturnsRawPipeAfterResultOK() async throws {
        try daemon.start()
        let handle = try await client.connect(deviceID: 3, port: 47810)
        XCTAssertEqual(daemon.connectPorts, [47810])
        try handle.write(contentsOf: Data("ping".utf8))
        let echoed = try XCTUnwrap(handle.readData(ofLength: 4) as Data?)
        XCTAssertEqual(String(decoding: echoed, as: UTF8.self), "ping", "no usbmux header after Result 0")
        try handle.close()
    }

    func testConnectFirstSkipsRefusedPorts() async throws {
        daemon.connectResult = { _, port in port < 47812 ? 3 : 0 }
        try daemon.start()
        let (port, handle) = try await client.connectFirst(phone, ports: 47810 ... 47815)
        XCTAssertEqual(port, 47812)
        XCTAssertEqual(daemon.connectPorts, [47810, 47811, 47812])
        try handle.close()
    }

    func testConnectRefusedUntrusted() async throws {
        daemon.connectResult = { _, _ in 3 }
        try daemon.start()
        do {
            _ = try await client.connectFirst(phone, ports: 47810 ... 47812)
            XCTFail("expected untrusted")
        } catch {
            XCTAssertEqual(error as? UsbmuxClient.ConnectError, .untrusted, "EC-1: no pair record")
        }
        XCTAssertEqual(daemon.connectPorts, [47810, 47811, 47812])

        daemon.pairRecords = [phone.udid] // trusted, app simply not running
        do {
            _ = try await client.connectFirst(phone, ports: 47810 ... 47810)
            XCTFail("expected refused")
        } catch {
            XCTAssertEqual(error as? UsbmuxClient.ConnectError, .refused)
        }
    }

    /// D1 (EC-1): the USB dial tells the picker "untrusted" only for a missing pair record.
    func testUsbCandidateReportsUntrustedOnlyWithoutPairRecord() {
        daemon.connectResult = { _, _ in 3 }
        XCTAssertNoThrow(try daemon.start())
        final class Reports: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            func add(_ v: Bool) { lock.withLock { values.append(v) } }
            var all: [Bool] { lock.withLock { values } }
        }
        let reports = Reports()
        let candidate = SessionController.usbCandidate(phone, usbmux: client, onTrust: { reports.add($0) })
        let first = expectation(description: "untrusted dial")
        candidate.dial(DispatchQueue(label: "dial")) { dialed in
            XCTAssertNil(dialed)
            first.fulfill()
        }
        wait(for: [first], timeout: 10)
        XCTAssertEqual(reports.all, [false])

        daemon.pairRecords = [phone.udid] // trusted, app not running: no trust report
        let second = expectation(description: "refused dial")
        candidate.dial(DispatchQueue(label: "dial")) { dialed in
            XCTAssertNil(dialed)
            second.fulfill()
        }
        wait(for: [second], timeout: 10)
        XCTAssertEqual(reports.all, [false])
    }

    func testBadDeviceStopsTheScan() async throws {
        daemon.connectResult = { _, _ in 2 }
        daemon.pairRecords = [phone.udid]
        try daemon.start()
        do {
            _ = try await client.connectFirst(phone, ports: 47810 ... 47815)
            XCTFail("expected badDevice")
        } catch {
            XCTAssertEqual(error as? UsbmuxClient.ConnectError, .badDevice)
        }
        XCTAssertEqual(daemon.connectPorts, [47810], "unplugged: no point trying other ports")
    }

    func testReconnectAfterSocketClose() throws {
        try daemon.start()
        client.start()
        waitUntil("first listen") { events == [.attached(phone)] }

        daemon.dropListeners() // usbmuxd restarted (EC-9)
        waitUntil("re-listen") {
            events == [.attached(phone), .detached(phone), .attached(phone)] && statuses.last == .listening
        }
        XCTAssertEqual(daemon.listenCount, 2)
        lock.withLock { XCTAssertTrue(statuses.contains(.reconnecting(attempt: 1))) }
    }

    func testDaemonMissingRetriesWithBackoffUntilItAppears() throws {
        client.start()
        waitUntil("backing off") { statuses.contains(.reconnecting(attempt: 2)) }
        lock.withLock { XCTAssertTrue(events.isEmpty) }

        try daemon.start()
        waitUntil("listening") { statuses.last == .listening && events == [.attached(phone)] }
    }

    func testStopEndsRetriesAndReportsDevicesGone() throws {
        try daemon.start()
        client.start()
        waitUntil("attached") { events == [.attached(phone)] }

        client.stop()
        waitUntil("stopped") { statuses.last == .stopped && events.last == .detached(phone) }
        daemon.dropListeners()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(daemon.listenCount, 1, "no reconnect after stop")
        XCTAssertEqual(client.currentStatus, .stopped)
    }

    func testDaemonUnavailableIsReportedForRequests() async {
        do {
            _ = try await client.connect(deviceID: 3, port: 47810)
            XCTFail("expected daemonUnavailable")
        } catch UsbmuxClient.ConnectError.daemonUnavailable {
        } catch {
            XCTFail("\(error)")
        }
    }

    /// Opt-in check against the real /var/run/usbmuxd: `TTB_USBMUX_LIVE=1 swift test --filter testLive`.
    /// Every trusted USB device must accept a tunnel to lockdownd (62078).
    func testLiveUsbmuxd() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TTB_USBMUX_LIVE"] == "1", "set TTB_USBMUX_LIVE=1")
        let live = UsbmuxClient(callbackQueue: callbacks)
        live.onEvent = { [unowned self] e in lock.withLock { events.append(e) } }
        live.onStatus = { [unowned self] s in lock.withLock { statuses.append(s) } }
        live.start()
        defer { live.stop() }
        waitUntil("listening") { statuses.last == .listening }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let devices = live.attachedDevices
        print("usbmuxd live: \(devices.count) USB device(s)")
        for device in devices {
            let trusted = try await live.hasPairRecord(udid: device.udid)
            print("  id=\(device.id) product=\(device.productId ?? 0) trusted=\(trusted)")
            guard trusted else { continue }
            let handle = try await live.connect(deviceID: device.id, port: 62078)
            try handle.close()
            do {
                _ = try await live.connectFirst(device, ports: 47810 ... 47811)
                print("  app port open")
            } catch {
                print("  47810…47811: \(error)")
            }
        }
    }
}
