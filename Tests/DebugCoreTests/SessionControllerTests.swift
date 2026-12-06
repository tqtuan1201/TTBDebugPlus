//
//  SessionControllerTests.swift
//  DebugCoreTests — C5: SessionController path mapping and the 10 Hz publish throttle
//

import Foundation
import Network
import XCTest
@testable import DebugCore

final class SessionControllerTests: XCTestCase {
    private var device: FakeDevice?

    override func tearDown() { device?.stop() }

    func testSimulatorRendezvousBecomesALivePathKnownByDeviceId() throws {
        let d = try FakeDevice(link: .simulator)
        device = d
        let port = try d.start()
        let r = Wire.Rendezvous(bundleId: "com.example.app", deviceId: d.deviceId, pid: 42, port: port, protoVer: 1,
                                simName: "Dev iPhone", simUDID: "SIM-1", ts: 0)
        let entry = SimulatorRendezvous.Entry(fileName: Wire.Rendezvous.fileName(simUDID: "SIM-1", pid: 42), rendezvous: r)
        let c = SessionController.simCandidate(entry)
        XCTAssertEqual(c.key, "sim:SIM-1-42.json")
        XCTAssertEqual(c.path, .simulator)
        XCTAssertEqual(c.deviceId, d.deviceId)
        XCTAssertEqual(c.name, "Dev iPhone")
        XCTAssertEqual(c.simUDID, "SIM-1")

        let dir = DeviceDirectory(store: InMemoryPairingStore(), macName: "Test Mac")
        defer { dir.stopAll(); dir.queue.sync {} }
        dir.upsert(c)
        eventually("live", timeout: 5) { dir.snapshot(of: d.deviceId)?.liveness?.kind == .live }
        XCTAssertEqual(dir.snapshot(of: d.deviceId)?.activePath, .simulator)
        // AC-5: the picker row names the Simulator by UDID.
        let snap = try XCTUnwrap(dir.snapshot(of: d.deviceId))
        XCTAssertEqual(snap.simUDID, "SIM-1")
        XCTAssertEqual(DevicePickerModel.rows([snap], now: 0).first?.simUDID, "SIM-1")
    }

    func testEveryLanServiceBecomesACandidateUnpairedOnesToo() {
        let paired = UUID(), stranger = UUID()
        let ep = NWEndpoint.hostPort(host: "127.0.0.1", port: 1)
        let services = [
            LanBrowser.Service(name: "Dev iPhone", deviceId: paired, endpoint: ep, interfaces: ["en0"], paired: true),
            LanBrowser.Service(name: "Other", deviceId: stranger, endpoint: ep, interfaces: ["en0"], paired: false),
        ]
        let out = SessionController.lanCandidates(services)
        XCTAssertEqual(out.map(\.key), ["lan:\(paired.uuidString)", "lan:\(stranger.uuidString)"],
                       "unpaired adverts are dialled too: they answer pairRequired (AC-8)")
        XCTAssertEqual(out.map(\.deviceId), [paired, stranger])
        XCTAssertEqual(Set(out.map(\.path)), [.lan])
    }

    func testPairingRelayCandidateHasNoDeviceIdAndUsesTheQrRoom() {
        let secret = SessionCrypto.makePairingSecret()
        let c = SessionController.relayCandidate(url: URL(string: "ws://127.0.0.1:1")!, key: SessionController.pairingRelayKey,
                                                 deviceId: nil, secret: secret, name: "iPhone (Relay)")
        XCTAssertEqual(c?.key, "relay:pairing")
        XCTAssertNil(c?.deviceId, "learnt from the helloAck of the phone that scanned")
        XCTAssertEqual(c?.path, .relay)
        XCTAssertNil(SessionController.relayCandidate(url: URL(string: "https://x")!, key: "k", deviceId: nil,
                                                      secret: secret, name: "x"))
    }

    @MainActor
    func testPairingSheetLifecycle() {
        let store = InMemoryPairingStore()
        let c = SessionController(store: store, macName: "Test Mac",
                                  rendezvousFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.startPairing(now: t0)
        let first = c.pairing
        XCTAssertEqual(first?.phase, .waiting)
        XCTAssertEqual(first?.uri.macId, store.macId)
        XCTAssertEqual(first?.uri.macName, "Test Mac")
        XCTAssertEqual(first?.uri.expiresAt, 1_000_300, "5 min")
        XCTAssertNil(first?.uri.relay)

        c.pairingTick(now: t0.addingTimeInterval(299))
        XCTAssertEqual(c.pairing?.phase, .waiting)
        c.pairingTick(now: t0.addingTimeInterval(300))
        XCTAssertEqual(c.pairing?.phase, .expired, "Refresh code")

        c.refreshPairing(now: t0.addingTimeInterval(301))
        XCTAssertEqual(c.pairing?.phase, .waiting)
        XCTAssertNotEqual(c.pairing?.uri.secret, first?.uri.secret, "a new code, a new secret")

        c.cancelPairing()
        XCTAssertNil(c.pairing)
    }

    func testUsbKeyAndAlias() {
        let d = Usbmux.Device(id: 7, udid: "00008101-ABC", connectionType: "USB", productId: nil)
        let c = SessionController.usbCandidate(d, usbmux: UsbmuxClient(callbackQueue: .main))
        XCTAssertEqual(c.key, "usb:7")
        XCTAssertEqual(c.alias, "usb:00008101-ABC")
        XCTAssertNil(c.deviceId, "learnt from helloAck")
        XCTAssertEqual(c.path, .usb)
    }

    func testThrottleCoalescesBurstsToAtMostTenPerSecond() {
        let q = DispatchQueue(label: "throttle-target")
        let t = PublishThrottle<Int, Int>(interval: 0.1, target: q)
        let lock = NSLock()
        var flushes: [[Int]] = []
        t.onFlush = { v in lock.withLock { flushes.append(v.sorted()) } }

        let start = Date()
        while Date().timeIntervalSince(start) < 0.5 {
            for k in 0 ..< 3 { t.update(k, k * 10) }
            Thread.sleep(forTimeInterval: 0.002)
        }
        t.remove(2)
        Thread.sleep(forTimeInterval: 0.25)
        q.sync {}
        let got = lock.withLock { flushes }
        XCTAssertLessThanOrEqual(got.count, 8, "≤ 10 Hz over ~0.6 s")
        XCTAssertGreaterThanOrEqual(got.count, 3)
        XCTAssertEqual(got.last, [0, 10], "the last flush carries the final state")
    }
}
