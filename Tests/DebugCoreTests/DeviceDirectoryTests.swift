//
//  DeviceDirectoryTests.swift
//  DebugCoreTests — C5: DeviceDirectory against a fake device reachable on several loopback paths
//
//  AC-10 USB → LAN failover in ≤ 3 s, no loss, no duplicates · make-before-break to a better
//  path · EC-2 one row per device (alias learnt from helloAck) · stale secret re-pairs on USB ·
//  EC-13 two Macs, `busy` retried · unplug with no other path → cableUnplugged · EC-8 sleep/wake ·
//  D3: AC-23 command round trip (HMAC both ways) · screenshots on the on-demand media link.
//

import Foundation
import XCTest
@testable import DebugCore

/// Collects what a `DeviceDirectory` emits (on its queue) for the test thread.
private final class DirectoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _updates: [DeviceDirectory.Snapshot] = []
    private var _records: [DeviceLink.Record] = []
    private var _sessions: [UUID] = []
    private var _messages: [WireMessage] = []

    func handle(_ e: DeviceDirectory.Event) {
        lock.withLock {
            switch e {
            case .deviceUpdated(let s): _updates.append(s)
            case .record(_, let r): _records.append(r)
            case .sessionStarted(_, _, let current, _): _sessions.append(current)
            case .message(_, let m): _messages.append(m)
            case .deviceRemoved, .pairedByQR: break
            }
        }
    }

    var updates: [DeviceDirectory.Snapshot] { lock.withLock { _updates } }
    var last: DeviceDirectory.Snapshot? { lock.withLock { _updates.last } }
    var records: [DeviceLink.Record] { lock.withLock { _records } }
    var sessions: [UUID] { lock.withLock { _sessions } }
    var messages: [WireMessage] { lock.withLock { _messages } }
}

/// A send's completion, read from the test thread.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool?
    func set(_ v: Bool) { lock.withLock { _value = v } }
    var value: Bool? { lock.withLock { _value } }
}

final class DeviceDirectoryTests: XCTestCase {
    private var device: FakeDevice?
    private var directories: [DeviceDirectory] = []

    override func tearDown() {
        for d in directories {
            d.stopAll()
            d.queue.sync {}
        }
        device?.stop()
    }

    // MARK: Setup

    private func makeDevice(link: WireLink, pairedMacs: [UUID: Data] = [:]) throws -> (FakeDevice, UInt16) {
        let d = try FakeDevice(link: link, pairedMacs: pairedMacs)
        device = d
        return (d, try d.start())
    }

    private func makeDirectory(store: PairingStore, reconnectWindow: TimeInterval = 30) -> (DeviceDirectory, DirectoryProbe) {
        var cfg = DeviceLinkSupervisor.Config(macId: store.macId, macName: "Test Mac", link: .usb)
        cfg.backoff = [0, 0.1, 0.2]
        cfg.reconnectWindow = reconnectWindow
        cfg.suspendedRetry = 0.3
        cfg.livenessInterval = 0.1
        cfg.handshakeTimeout = 2
        let dir = DeviceDirectory(store: store, macName: "Test Mac", template: cfg)
        let probe = DirectoryProbe()
        dir.onEvent = { probe.handle($0) }
        directories.append(dir)
        return (dir, probe)
    }

    private func candidate(_ key: String, _ path: TransportPath, port: UInt16, deviceId: UUID?,
                           alias: String? = nil) -> DeviceDirectory.Candidate {
        var ws = WSLink.Config()
        ws.pingInterval = 0.3
        ws.connectTimeout = 1
        return .init(key: key, path: path, deviceId: deviceId, alias: alias, name: "Dev iPhone") { q, done in
            done(.init(transport: WSLink(loopbackPort: port, config: ws, queue: q)))
        }
    }

    private func seqs(_ records: [DeviceLink.Record]) -> [UInt64] { records.map(\.seq) }

    // MARK: AC-10 failover

    func testUsbToLanFailoverWithinThreeSecondsWithoutLossOrDuplicates() throws {
        let macId = UUID()
        let secret = SessionCrypto.makePairingSecret()
        let (d, usbPort) = try makeDevice(link: .usb, pairedMacs: [macId: secret])
        let lanPort = try d.openPath(link: .lan)
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: secret])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("usb:1", .usb, port: usbPort, deviceId: d.deviceId))
        dir.upsert(candidate("lan:1", .lan, port: lanPort, deviceId: d.deviceId))
        eventually("live on USB", timeout: 5) { p.last?.activePath == .usb && d.liveCount(port: lanPort) == 0 }
        XCTAssertEqual(p.last?.paths, [.usb, .lan])

        d.log(5)
        eventually("first records") { p.records.count == 5 }

        let cut = DeviceLink.uptime()
        d.closePath(usbPort)
        d.log(5)
        eventually("live on LAN", timeout: 5) { p.last?.activePath == .lan }
        let failover = DeviceLink.uptime() - cut
        XCTAssertLessThanOrEqual(failover, 3, "AC-10: failover took \(failover) s")

        eventually("records after failover", timeout: 5) { p.records.count >= 10 }
        d.log(2)
        eventually("live records on LAN") { p.records.count >= 12 }
        XCTAssertEqual(seqs(p.records), Array(1 ... 12), "no loss, no duplicate")
        XCTAssertEqual(p.sessions.count, 1, "one device session across both paths")
    }

    // MARK: Make-before-break

    func testBetterPathTakesOverWithoutDroppingLive() throws {
        let macId = UUID()
        let secret = SessionCrypto.makePairingSecret()
        let (d, lanPort) = try makeDevice(link: .lan, pairedMacs: [macId: secret])
        let usbPort = try d.openPath(link: .usb)
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: secret])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("lan:1", .lan, port: lanPort, deviceId: d.deviceId))
        eventually("live on LAN", timeout: 5) { p.last?.activePath == .lan }
        d.log(3)
        eventually("records on LAN") { p.records.count == 3 }
        let before = p.updates.count

        dir.upsert(candidate("usb:1", .usb, port: usbPort, deviceId: d.deviceId))
        eventually("live on USB", timeout: 5) { p.last?.activePath == .usb }
        eventually("LAN link closed after USB went live") { d.liveCount(port: lanPort) == 0 }
        XCTAssertTrue(p.updates.dropFirst(before).allSatisfy { $0.liveness?.kind == .live },
                      "the row stays Live during the switch")

        d.log(3)
        eventually("records on USB") { p.records.count >= 6 }
        XCTAssertEqual(seqs(p.records), Array(1 ... 6))
    }

    // MARK: EC-2 one row per device

    func testUnknownUsbPathMergesIntoTheSameDeviceAndLearnsAlias() throws {
        let macId = UUID()
        let secret = SessionCrypto.makePairingSecret()
        let (d, lanPort) = try makeDevice(link: .lan, pairedMacs: [macId: secret])
        let usbPort = try d.openPath(link: .usb)
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: secret])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("lan:1", .lan, port: lanPort, deviceId: d.deviceId))
        eventually("live on LAN", timeout: 5) { p.last?.activePath == .lan }

        // USB knows only the udid before the handshake.
        dir.upsert(candidate("usb:7", .usb, port: usbPort, deviceId: nil, alias: "usb:udid-7"))
        eventually("live on USB", timeout: 5) { p.last?.activePath == .usb }
        XCTAssertEqual(dir.snapshots.count, 1, "EC-2: one row")
        XCTAssertEqual(dir.snapshots.first?.paths, [.usb, .lan])
        XCTAssertEqual(store.deviceId(forAlias: "usb:udid-7"), d.deviceId)
        // The unsigned USB hello re-paired; Mac and device agree on the new secret.
        XCTAssertEqual(store.secret(for: d.deviceId), d.secret(for: macId))
        XCTAssertEqual(Set(p.updates.map(\.deviceId)), [d.deviceId])
    }

    // MARK: Stale secret

    func testStaleSecretOnUsbRepairsInBand() throws {
        let macId = UUID()
        let old = SessionCrypto.makePairingSecret()
        let (d, usbPort) = try makeDevice(link: .usb) // the app forgot this Mac
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: old])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("usb:1", .usb, port: usbPort, deviceId: d.deviceId))
        eventually("live after re-pair", timeout: 5) { p.last?.liveness?.kind == .live }
        let new = try XCTUnwrap(store.secret(for: d.deviceId))
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(d.secret(for: macId), new)
    }

    /// Review 2026-12-06 (HIGH): a local process writes a Simulator rendezvous file that claims
    /// a real USB device's id and answers needsPair. The Mac must keep that device's secret.
    func testSimulatorPathCannotReplaceTheSecretOfAUsbDevice() throws {
        let macId = UUID()
        let real = SessionCrypto.makePairingSecret()
        let (d, simPort) = try makeDevice(link: .simulator) // the forger knows no secret
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: real])
        store.setAlias("usb:udid-real", deviceId: d.deviceId)
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("sim:forged", .simulator, port: simPort, deviceId: d.deviceId))
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(store.secret(for: d.deviceId), real, "the USB device's secret is kept")
        // The pair exchange may hand the forger a fresh secret, but the Mac never stores it,
        // so it signs nothing the Mac accepts.
        XCTAssertNotEqual(d.secret(for: macId), real)
        XCTAssertFalse(p.updates.contains { $0.liveness?.kind == .live })
    }

    func testStaleSecretOnLanStaysAuthFailed() throws {
        let macId = UUID()
        let (d, lanPort) = try makeDevice(link: .lan)
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: SessionCrypto.makePairingSecret()])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("lan:1", .lan, port: lanPort, deviceId: d.deviceId))
        eventually("authFailed", timeout: 5) { p.last?.liveness == .disconnected(.authFailed) }
        XCTAssertNil(d.secret(for: macId), "LAN never pairs in-band")
    }

    /// F2 #4 (real device): a QR pairing replaced the device's secret for this Mac, the Mac
    /// kept the old one. The device signs its `bye(.badHmac)` with the new secret, which the Mac
    /// cannot verify: USB must still re-pair in-band, never read "App exited".
    func testDeviceHoldsOtherSecretOnUsbRepairsInBand() throws {
        let macId = UUID()
        let old = SessionCrypto.makePairingSecret()
        let (d, usbPort) = try makeDevice(link: .usb, pairedMacs: [macId: SessionCrypto.makePairingSecret()])
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: old])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("usb:1", .usb, port: usbPort, deviceId: d.deviceId))
        eventually("live after re-pair", timeout: 5) { p.last?.liveness?.kind == .live }
        let new = try XCTUnwrap(store.secret(for: d.deviceId))
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(d.secret(for: macId), new)
        XCTAssertFalse(p.updates.contains { $0.liveness == .disconnected(.appExited) })
    }

    func testDeviceHoldsOtherSecretOnLanIsAuthFailed() throws {
        let macId = UUID()
        let theirs = SessionCrypto.makePairingSecret()
        let (d, lanPort) = try makeDevice(link: .lan, pairedMacs: [macId: theirs])
        let store = InMemoryPairingStore(macId: macId, secrets: [d.deviceId: SessionCrypto.makePairingSecret()])
        let (dir, p) = makeDirectory(store: store)

        dir.upsert(candidate("lan:1", .lan, port: lanPort, deviceId: d.deviceId))
        eventually("authFailed", timeout: 5) { p.last?.liveness == .disconnected(.authFailed) }
        XCTAssertFalse(p.updates.contains { $0.liveness == .disconnected(.appExited) })
        XCTAssertEqual(d.secret(for: macId), theirs, "LAN never pairs in-band")
    }

    // MARK: EC-13 two Macs

    func testTwoMacsShareTheDeviceAndBusyIsRetried() throws {
        let (d, port) = try makeDevice(link: .simulator)
        d.configure(.init(maxControl: 1))
        let (dirA, a) = makeDirectory(store: InMemoryPairingStore())
        let (dirB, b) = makeDirectory(store: InMemoryPairingStore())

        dirA.upsert(candidate("sim:a", .simulator, port: port, deviceId: d.deviceId))
        eventually("Mac A live", timeout: 5) { a.last?.liveness?.kind == .live }
        dirB.upsert(candidate("sim:a", .simulator, port: port, deviceId: d.deviceId))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertNotEqual(b.last?.liveness?.kind, .live, "busy: one control link only")
        XCTAssertNotEqual(b.last?.liveness?.kind, .disconnected, "busy is not final")

        d.configure(.init(maxControl: 2))
        eventually("Mac B live once there is room", timeout: 5) { b.last?.liveness?.kind == .live }
        d.log(3)
        eventually("both Macs get every record") { a.records.count == 3 && b.records.count == 3 }
        XCTAssertNotEqual(dirA.store.macId, dirB.store.macId)
        XCTAssertNotNil(d.secret(for: dirA.store.macId))
        XCTAssertNotNil(d.secret(for: dirB.store.macId))
    }

    // MARK: Unplug

    func testUnplugWithNoOtherPathIsCableUnplugged() throws {
        let (d, port) = try makeDevice(link: .usb)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        dir.upsert(candidate("usb:1", .usb, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }

        d.closePath(port)
        dir.remove(key: "usb:1")
        eventually("cableUnplugged") { p.last?.liveness == .disconnected(.cableUnplugged) }
        XCTAssertEqual(p.last?.paths, [])
        XCTAssertEqual(dir.snapshots.count, 1, "the row stays, with its reason")
    }

    /// F2 matrix #8: the Simulator app quit or was killed, so its rendezvous file went away —
    /// the row says "App exited", not "No response".
    func testSimulatorFileGoneIsAppExited() throws {
        let (d, port) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        dir.upsert(candidate("sim:a", .simulator, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }

        d.closePath(port)
        dir.remove(key: "sim:a")
        eventually("appExited") { p.last?.liveness == .disconnected(.appExited) }
        XCTAssertEqual(dir.snapshots.count, 1, "the row stays, with its reason")
    }

    /// F2 matrix #8: the app is relaunched in the same Simulator — a new rendezvous file
    /// (new pid, same deviceId) arrives before the old one is lost. The row goes
    /// Reconnecting → Live and never reads Disconnected in between.
    func testSimulatorRelaunchNeverFlashesDisconnected() throws {
        let (d, port1) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        dir.upsert(candidate("sim:a", .simulator, port: port1, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }

        d.closePath(port1)
        eventually("reconnecting", timeout: 3) { p.last?.liveness?.kind == .reconnecting }
        let mark = p.updates.count
        let port2 = try d.openPath(link: .simulator)
        dir.upsert(candidate("sim:b", .simulator, port: port2, deviceId: d.deviceId))
        dir.remove(key: "sim:a")
        eventually("live again", timeout: 5) { p.last?.liveness?.kind == .live }
        let between = p.updates.dropFirst(mark).compactMap(\.liveness?.kind)
        XCTAssertFalse(between.contains(.disconnected), "\(between)")
    }

    // MARK: F1 — USB keeps dialling past the window

    /// F1 soak: after a kill the USB path keeps dialling (to find a relaunch), so its
    /// supervisor never finishes — the row must still turn Disconnected once the window is
    /// over, then Live again when the app comes back.
    func testUsbRowTurnsDisconnectedPastTheWindowThenLiveOnRelaunch() throws {
        let (d, port) = try makeDevice(link: .usb)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore(), reconnectWindow: 1)
        dir.upsert(candidate("usb:1", .usb, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }
        let s1 = d.currentSessionId

        d.configure(.init(accepting: false))
        d.kill()
        eventually("reconnecting", timeout: 3) { p.last?.liveness?.kind == .reconnecting }
        eventually("disconnected past the window", timeout: 6) { p.last?.liveness?.kind == .disconnected }

        d.configure(.init(accepting: true))
        d.restart()
        eventually("live in the relaunched app", timeout: 8) { p.last?.liveness?.kind == .live }
        XCTAssertNotEqual(d.currentSessionId, s1)
    }

    // MARK: EC-8 sleep / wake

    func testSleepBlamesMacAsleepAndWakeRedialsAtOnce() throws {
        let (d, port) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore(), reconnectWindow: 1)
        dir.upsert(candidate("sim:1", .simulator, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }

        dir.noteSleep()
        d.configure(.init(accepting: false))
        d.kill()
        eventually("disconnected(macAsleep)", timeout: 5) { p.last?.liveness == .disconnected(.macAsleep) }

        d.configure(.init(accepting: true))
        let wake = DeviceLink.uptime()
        dir.noteWake()
        eventually("live after wake", timeout: 3) { p.last?.liveness?.kind == .live }
        XCTAssertLessThan(DeviceLink.uptime() - wake, 2, "wake re-dials without waiting for backoff")
    }

    // MARK: D3 — commands and media

    /// AC-23: `setAppearance` from the Mac reaches the app and the result comes back. Both
    /// frames carry HMAC on the Simulator link (§10), and the link checks it, so a result
    /// that arrives is a verified one.
    func testSetAppearanceCommandRoundTrips() throws {
        let (d, port) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        dir.upsert(candidate("sim:1", .simulator, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }

        let cmd = Wire.Command(args: .object(["style": .string("dark")]), id: UUID(), name: "setAppearance")
        let sent = Flag()
        dir.send(.command, body: try Wire.encode(cmd), to: d.deviceId) { sent.set($0) }
        eventually("result") { p.messages.contains { $0.type == .commandResult } }
        XCTAssertEqual(sent.value, true)
        XCTAssertEqual(d.commandsReceived, ["setAppearance"])
        let m = try XCTUnwrap(p.messages.first { $0.type == .commandResult })
        let result = try Wire.decode(Wire.CommandResult.self, from: m.body)
        XCTAssertEqual(result.id, cmd.id)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.data?["style"]?.stringValue, "dark")
    }

    /// Screenshots go over a second link on the media channel, opened on the first request and
    /// reused after; the control link and its records are untouched.
    func testScreenshotOpensOneMediaLinkAndReusesIt() throws {
        let (d, port) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        dir.upsert(candidate("sim:1", .simulator, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }
        XCTAssertFalse(dir.hasMediaLink(d.deviceId), "no media link until a screenshot is asked for")

        let first = Wire.ScreenshotRequest(id: UUID(), quality: 0.6, scale: 0.5)
        dir.sendMedia(.screenshotRequest, body: try Wire.encode(first), to: d.deviceId)
        eventually("first chunk", timeout: 5) { p.messages.contains { $0.type == .screenshotChunk } }
        let chunk = try XCTUnwrap(p.messages.first { $0.type == .screenshotChunk })
        let (header, jpeg) = try ScreenshotChunkHeader.decode(chunk.body)
        XCTAssertEqual(header.id, first.id)
        XCTAssertEqual(header.width, 390)
        XCTAssertEqual(jpeg, FakeDevice.fakeJPEG)
        XCTAssertEqual(d.mediaCount, 1)
        XCTAssertEqual(d.liveCount, 1, "the control link stays alone on control")

        let second = Wire.ScreenshotRequest(id: UUID(), quality: 0.6, scale: 0.5)
        dir.sendMedia(.screenshotRequest, body: try Wire.encode(second), to: d.deviceId)
        eventually("second chunk") { p.messages.filter { $0.type == .screenshotChunk }.count == 2 }
        XCTAssertEqual(d.mediaCount, 1, "the media link is reused")
        XCTAssertEqual(d.screenshotRequests, 2)

        d.log(3)
        eventually("records still flow on control") { p.records.count == 3 }
    }

    /// No live path: the request fails at once instead of waiting. Losing the last path closes
    /// the media link.
    func testMediaFailsWithoutLivePathAndClosesWithIt() throws {
        let (d, port) = try makeDevice(link: .simulator)
        let (dir, p) = makeDirectory(store: InMemoryPairingStore())
        let early = Flag()
        dir.sendMedia(.screenshotRequest, body: Data(), to: d.deviceId) { early.set($0) }
        eventually("fails at once") { early.value == false }

        dir.upsert(candidate("sim:1", .simulator, port: port, deviceId: d.deviceId))
        eventually("live", timeout: 5) { p.last?.liveness?.kind == .live }
        let req = Wire.ScreenshotRequest(id: UUID(), quality: 0.5, scale: 0.5)
        dir.sendMedia(.screenshotRequest, body: try Wire.encode(req), to: d.deviceId)
        eventually("chunk", timeout: 5) { p.messages.contains { $0.type == .screenshotChunk } }
        XCTAssertTrue(dir.hasMediaLink(d.deviceId))

        dir.remove(key: "sim:1")
        eventually("media link closed with the path") { !dir.hasMediaLink(d.deviceId) }
        eventually("device sees it close") { d.mediaCount == 0 }
    }
}
