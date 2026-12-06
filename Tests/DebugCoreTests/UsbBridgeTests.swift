//
//  UsbBridgeTests.swift
//  DebugCoreTests — 2-TECH_DESIGN.md §2.2: usbmux pipe ↔ loopback TCP (AC-4)
//

import Foundation
import Network
import XCTest
@testable import DebugCore

final class UsbBridgeTests: XCTestCase {
    private let lock = NSLock()
    private var reasons: [UsbBridge.CloseReason] = []

    private func makeBridge(pipe fd: Int32, acceptTimeout: TimeInterval = 5) -> UsbBridge {
        makeBridge(pipe: FileHandle(fileDescriptor: fd, closeOnDealloc: true), acceptTimeout: acceptTimeout)
    }

    private func makeBridge(pipe: FileHandle, acceptTimeout: TimeInterval = 5) -> UsbBridge {
        let bridge = UsbBridge(pipe: pipe, acceptTimeout: acceptTimeout)
        bridge.onClose = { [unowned self] r in lock.withLock { reasons.append(r) } }
        return bridge
    }

    private var closeReasons: [UsbBridge.CloseReason] { lock.withLock { reasons } }

    func testCopiesBytesBothWays() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe)
        let local = try FD.connectLoopback(try await bridge.start())
        defer { close(local) }

        XCTAssertTrue(FD.writeAll(local, Data("to-device".utf8)))
        XCTAssertEqual(FD.read(device, count: 9), Data("to-device".utf8))
        XCTAssertTrue(FD.writeAll(device, Data("to-mac".utf8)))
        XCTAssertEqual(FD.read(local, count: 6), Data("to-mac".utf8))
        bridge.close()
        eventually("stopped") { closeReasons == [.stopped] }
    }

    /// T2 spike volume: 12 × 512 KB each way, byte-exact, with back-pressure.
    func testLargeTransferIntegrityBothDirections() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe)
        let local = try FD.connectLoopback(try await bridge.start())
        defer { close(local) }

        let up = (0 ..< 12).reduce(into: Data()) { $0 += Self.payload(512 * 1024, seed: UInt8($1)) }
        let down = (0 ..< 12).reduce(into: Data()) { $0 += Self.payload(512 * 1024, seed: UInt8(100 + $1)) }
        let writers = DispatchGroup()
        DispatchQueue.global().async(group: writers) { XCTAssertTrue(FD.writeAll(local, up)) }
        DispatchQueue.global().async(group: writers) { XCTAssertTrue(FD.writeAll(device, down)) }
        var gotUp: Data?
        var gotDown: Data?
        let readers = DispatchGroup()
        DispatchQueue.global().async(group: readers) { gotUp = FD.read(device, count: up.count) }
        DispatchQueue.global().async(group: readers) { gotDown = FD.read(local, count: down.count) }
        XCTAssertEqual(readers.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(writers.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(gotUp, up)
        XCTAssertEqual(gotDown, down)
        XCTAssertTrue(closeReasons.isEmpty)
        bridge.close()
    }

    func testDeviceEOFClosesTheLocalSide() async throws {
        let (device, pipe) = try FD.socketPair()
        let bridge = makeBridge(pipe: pipe)
        let local = try FD.connectLoopback(try await bridge.start())
        defer { close(local) }
        _ = bridge
        try await Task.sleep(nanoseconds: 100_000_000)
        close(device) // app exited / cable pulled
        eventually("deviceClosed") { closeReasons == [.deviceClosed] }
        XCTAssertNil(FD.read(local, count: 1), "the WSLink side sees EOF")
    }

    func testLocalCloseGivesTheDeviceEOF() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe)
        let local = try FD.connectLoopback(try await bridge.start())
        _ = bridge
        try await Task.sleep(nanoseconds: 100_000_000)
        close(local)
        eventually("localClosed") { closeReasons == [.localClosed] }
        XCTAssertNil(FD.read(device, count: 1), "pipe closed → device listener sees EOF")
    }

    func testStopClosesBothSides() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe)
        let local = try FD.connectLoopback(try await bridge.start())
        defer { close(local) }
        try await Task.sleep(nanoseconds: 100_000_000)
        bridge.close()
        bridge.close()
        eventually("stopped once") { closeReasons == [.stopped] }
        XCTAssertNil(FD.read(device, count: 1))
        XCTAssertNil(FD.read(local, count: 1))
    }

    /// F1 soak: a bridge dropped while connected (owner gone before `close()`) must not trap
    /// on its suspended write source, and the device must see EOF.
    func testDroppingAConnectedBridgeWithoutCloseIsSafe() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        var bridge: UsbBridge? = UsbBridge(pipe: FileHandle(fileDescriptor: pipe, closeOnDealloc: false))
        let local = try FD.connectLoopback(try await bridge!.start())
        defer { close(local) }
        XCTAssertTrue(FD.writeAll(local, Data("x".utf8)))
        XCTAssertEqual(FD.read(device, count: 1), Data("x".utf8))
        weak var weakBridge = bridge
        bridge = nil
        eventually("bridge freed") { weakBridge == nil }
        var pfd = pollfd(fd: device, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pfd, 1, 3_000), 1, "device side wakes up")
        XCTAssertNil(FD.read(device, count: 1), "device side sees EOF")
    }

    func testAcceptTimeoutClosesThePipe() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe, acceptTimeout: 0.2)
        _ = try await bridge.start()
        eventually("acceptTimeout") { closeReasons == [.acceptTimeout] }
        XCTAssertNil(FD.read(device, count: 1))
    }

    func testOnlyOneLocalConnectionIsAccepted() async throws {
        let (device, pipe) = try FD.socketPair()
        defer { close(device) }
        let bridge = makeBridge(pipe: pipe)
        let port = try await bridge.start()
        let first = try FD.connectLoopback(port)
        defer { close(first) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertThrowsError(try FD.connectLoopback(port), "listener is gone after the first accept")
        bridge.close()
    }

    // MARK: Full USB chain

    /// UsbmuxClient (fake usbmuxd) → UsbBridge → WSLink → device WebSocket listener.
    func testUsbmuxBridgeWSLinkChainCarriesLargeMessages() async throws {
        let server = try WSEchoServer()
        let wsPort = try server.start()
        defer { server.stop() }
        let daemon = FakeUsbmuxd()
        daemon.devices = [FakeUsbmuxd.attached(3, udid: "00008101-AAA")]
        // usbmuxd forwards the pipe to the device's listener port.
        daemon.connectHandler = { fd in
            guard let device = try? FD.connectLoopback(wsPort) else { close(fd); return }
            FD.splice(fd, device)
        }
        try daemon.start()
        defer { daemon.stop() }
        var config = UsbmuxClient.Config()
        config.socketPath = daemon.path
        let client = UsbmuxClient(config: config, callbackQueue: DispatchQueue(label: "chain"))
        defer { client.stop() }

        let phone = Usbmux.Device(id: 3, udid: "00008101-AAA", connectionType: "USB", productId: nil)
        let (_, handle) = try await client.connectFirst(phone, ports: 47810 ... 47815)
        let bridge = makeBridge(pipe: handle) // the bridge owns the pipe from here
        let link = WSLink(loopbackPort: try await bridge.start())
        let inbox = NSLock()
        var echoes: [Data] = []
        link.onMessage = { d in inbox.withLock { echoes.append(d) } }
        link.start()
        eventually("ready over USB") { link.state == .ready }

        let messages = (0 ..< 12).map { Self.payload(512 * 1024, seed: UInt8($0)) } + [Self.payload(16 * 1024 * 1024, seed: 9)]
        for m in messages { link.send(m) }
        eventually("all echoes", timeout: 20) { inbox.withLock { echoes.count } == messages.count }
        XCTAssertEqual(inbox.withLock { echoes }, messages)

        // Device app exits: the bridge sees EOF and the link closes.
        server.resetAll()
        eventually("link closed") { if case .closed = link.state { return true } else { return false } }
        eventually("bridge closed") { !closeReasons.isEmpty }
        link.cancel()
        bridge.close()
    }
}
