//
//  LanBrowserTests.swift
//  DebugCoreTests — 2-TECH_DESIGN.md §2.4 / PROTOCOL.md §2.3 (AC-7)
//

import Foundation
import Network
import XCTest
@testable import DebugCore

final class LanBrowserTests: XCTestCase {
    private let did = UUID(uuidString: "9F2C1E4A-0B7D-4C3E-8A61-2D5F0E9B7C10")!
    private let other = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func result(_ name: String, txt: [String: String], interfaces: [String] = ["en0"]) -> LanBrowser.RawResult {
        .init(endpoint: .service(name: name, type: LanBrowser.serviceType, domain: "local.", interface: nil),
              txt: txt, interfaces: interfaces)
    }

    // MARK: TXT

    func testParsesValidTXT() {
        XCTAssertEqual(LanBrowser.parseTXT(["did": did.uuidString, "v": "1"]), .init(deviceId: did, version: "1"))
        XCTAssertEqual(LanBrowser.parseTXT(["did": did.uuidString.lowercased(), "v": "1"])?.deviceId, did)
    }

    func testRejectsBadTXT() {
        XCTAssertNil(LanBrowser.parseTXT([:]))
        XCTAssertNil(LanBrowser.parseTXT(["did": did.uuidString]), "missing v")
        XCTAssertNil(LanBrowser.parseTXT(["v": "1"]), "missing did")
        XCTAssertNil(LanBrowser.parseTXT(["did": "not-a-uuid", "v": "1"]))
        XCTAssertNil(LanBrowser.parseTXT(["did": did.uuidString, "v": "2"]), "other protocol version")
    }

    // MARK: Paired / not paired (AC-7)

    func testPairedAndUnpairedServicesAreBothListed() {
        let services = LanBrowser.services(from: [
            result("Dev iPhone", txt: ["did": did.uuidString, "v": "1"]),
            result("Test iPad", txt: ["did": other.uuidString, "v": "1"]),
            result("Old build", txt: ["did": UUID().uuidString, "v": "0"]),
            result("Garbage", txt: [:]),
        ], isPaired: { $0 == self.did })
        XCTAssertEqual(services.map(\.name), ["Dev iPhone", "Test iPad"])
        XCTAssertEqual(services.first { $0.deviceId == did }?.paired, true)
        XCTAssertEqual(services.first { $0.deviceId == other }?.paired, false, "shown as \"Chưa ghép\"")
    }

    func testSameDeviceOnTwoInterfacesIsOneRow() {
        let services = LanBrowser.services(from: [
            result("Dev iPhone", txt: ["did": did.uuidString, "v": "1"], interfaces: ["en0"]),
            result("Dev iPhone", txt: ["did": did.uuidString, "v": "1"], interfaces: ["en7"]),
        ], isPaired: { _ in true })
        XCTAssertEqual(services.count, 1)
        XCTAssertEqual(services.first?.interfaces, ["en0", "en7"])
    }

    func testRefreshPairingRepublishes() {
        let browser = LanBrowser(isPaired: { _ in false })
        var published: [[LanBrowser.Service]] = []
        browser.onChange = { published.append($0) }
        browser.refreshPairing()
        browser.queue.sync {}
        XCTAssertTrue(published.isEmpty, "no change, nothing published")
    }

    // MARK: Live Bonjour (skips when mDNS is unavailable)

    /// A listener advertising `_ttbdebug._tcp` with the device TXT is found by the browser.
    func testFindsAnAdvertisedListener() throws {
        let listener = try NWListener(using: .tcp)
        let name = "ttb-test-\(UUID().uuidString.prefix(8))"
        var txt = NWTXTRecord()
        txt["did"] = did.uuidString
        txt["v"] = "1"
        listener.service = NWListener.Service(name: name, type: LanBrowser.serviceType, domain: "local.", txtRecord: txt)
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: DispatchQueue(label: "adv"))
        defer { listener.cancel() }

        let browser = LanBrowser(isPaired: { $0 == self.did }, domain: "local.")
        let lock = NSLock()
        var found: LanBrowser.Service?
        browser.onChange = { services in lock.withLock { found = services.first { $0.name == name } } }
        browser.start()
        defer { browser.stop() }

        let end = Date().addingTimeInterval(5)
        while Date() < end, lock.withLock({ found }) == nil { Thread.sleep(forTimeInterval: 0.05) }
        guard let service = lock.withLock({ found }) else {
            throw XCTSkip("Bonjour browse returned nothing (no mDNS / local network access here)")
        }
        XCTAssertEqual(service.deviceId, did)
        XCTAssertTrue(service.paired)
    }
}
