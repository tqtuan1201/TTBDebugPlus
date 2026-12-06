//
//  PairingQRTests.swift
//  DebugCoreTests — D2 (AC-27, 7-DESIGN-AUDIT §3.3): the QR the Mac shows, and its timer
//

import Foundation
import XCTest
@testable import DebugCore

final class PairingQRTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testParseQR() throws {
        let relay = URL(string: "wss://relay.example.com/ws")!
        let s = PairingSession.start(macId: UUID(), macName: "Dev Mac & Co", relay: relay, now: now)
        let parsed = try PairingURI.parse(s.uri.uri, now: now)
        XCTAssertEqual(parsed, s.uri, "round trip, relay and a name that needs escaping included")
        XCTAssertEqual(parsed.secret.count, SessionCrypto.secretSize)
        XCTAssertTrue(s.uri.uri.hasPrefix("ttbdebug://pair?v=1&"))

        let noRelay = PairingSession.start(macId: UUID(), macName: "Mac", relay: nil, now: now)
        XCTAssertNil(try PairingURI.parse(noRelay.uri.uri, now: now).relay)

        XCTAssertThrowsError(try PairingURI.parse(s.uri.uri, now: now.addingTimeInterval(301))) {
            XCTAssertEqual($0 as? PairingURI.ParseError, .expired)
        }
        XCTAssertThrowsError(try PairingURI.parse(s.uri.uri.replacingOccurrences(of: "v=1", with: "v=2"), now: now)) {
            XCTAssertEqual($0 as? PairingURI.ParseError, .unsupportedVersion)
        }
        let shortSecret = s.uri.uri.replacingOccurrences(of: "s=\(PairingURI.base64URL(s.uri.secret))", with: "s=AAAA")
        XCTAssertThrowsError(try PairingURI.parse(shortSecret, now: now)) {
            XCTAssertEqual($0 as? PairingURI.ParseError, .badSecret)
        }
        XCTAssertThrowsError(try PairingURI.parse("ttbdebug://other?v=1", now: now)) {
            XCTAssertEqual($0 as? PairingURI.ParseError, .notPairURI)
        }
    }

    /// Review 2026-12-06: a forged far-future expiry, a non-WebSocket relay and a hostile
    /// name are refused or cleaned at parse time.
    func testParseRejectsForgedFields() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let base = PairingURI(macId: UUID(), macName: "Mac", secret: Data(repeating: 1, count: SessionCrypto.secretSize),
                              expiresAt: 1_800_000_000 + 300, relay: nil)
        XCTAssertNoThrow(try PairingURI.parse(base.uri, now: now))

        var forever = base
        forever.expiresAt = 1_800_000_000 + 86_400
        XCTAssertThrowsError(try PairingURI.parse(forever.uri, now: now)) {
            XCTAssertEqual($0 as? PairingURI.ParseError, .missingField("e"))
        }

        var http = base
        http.relay = URL(string: "http://evil.example.com")
        XCTAssertNil(try PairingURI.parse(http.uri, now: now).relay)
        var ws = base
        ws.relay = URL(string: "ws://10.0.0.2:8080/ws")
        XCTAssertEqual(try PairingURI.parse(ws.uri, now: now).relay, ws.relay)

        var named = base
        named.macName = "Bad\u{07}\nName" + String(repeating: "x", count: 200)
        let name = try PairingURI.parse(named.uri, now: now).macName
        XCTAssertEqual(name.count, PairingURI.maxNameLength)
        XCTAssertTrue(name.hasPrefix("BadName"))
    }

    func testEveryCodeHasItsOwnSecret() {
        let a = PairingSession.start(macId: UUID(), macName: "Mac", relay: nil, now: now)
        let b = PairingSession.start(macId: UUID(), macName: "Mac", relay: nil, now: now)
        XCTAssertNotEqual(a.uri.secret, b.uri.secret)
    }

    func testExpiryCountdown() {
        let s = PairingSession.start(macId: UUID(), macName: "Mac", relay: nil, now: now)
        XCTAssertEqual(s.remaining(now: now), 300)
        XCTAssertEqual(PairingSession.countdown(s.remaining(now: now)), "5:00")
        XCTAssertEqual(PairingSession.countdown(s.remaining(now: now.addingTimeInterval(240.5))), "1:00")
        XCTAssertEqual(PairingSession.countdown(s.remaining(now: now.addingTimeInterval(299.2))), "0:01")
        XCTAssertEqual(s.remaining(now: now.addingTimeInterval(400)), 0)
        XCTAssertEqual(PairingSession.countdown(0), "0:00")
    }

    func testOpenPhases() {
        var s = PairingSession.start(macId: UUID(), macName: "Mac", relay: nil, now: now)
        XCTAssertTrue(s.isOpen)
        s.phase = .handshaking(name: "Dev iPhone"); XCTAssertTrue(s.isOpen)
        s.phase = .failed(message: "x"); XCTAssertTrue(s.isOpen, "Try again keeps the sheet")
        s.phase = .paired(deviceId: UUID(), name: "Dev iPhone"); XCTAssertFalse(s.isOpen)
        s.phase = .expired; XCTAssertFalse(s.isOpen)
    }

    func testOnlyActionableReasonsFailThePairing() {
        XCTAssertNotNil(PairingSession.failureMessage(.clockSkew))
        XCTAssertNotNil(PairingSession.failureMessage(.protoMismatch))
        XCTAssertNil(PairingSession.failureMessage(.authFailed), "expected until the phone has scanned")
        XCTAssertNil(PairingSession.failureMessage(.pairRequired))
        XCTAssertNil(PairingSession.failureMessage(.noResponse))
    }

    // MARK: AC-31 — no silent spinner past 30 s

    private func row(_ id: UUID, _ liveness: LivenessState?, path: TransportPath = .usb) -> DevicePickerRow {
        DevicePickerModel.rows([.init(deviceId: id, name: "Dev iPhone", helloAck: nil, liveness: liveness,
                                      activePath: nil, paths: [path], paired: true)], now: 0)[0]
    }

    func testConnectingClockStartsStopsAndKeepsItsStart() {
        let a = UUID(), b = UUID()
        var clock = ConnectingClock()
        clock.update([row(a, nil), row(b, .live(link: .usb))], now: 100)
        XCTAssertEqual(clock.waited(a, now: 112), 12)
        XCTAssertNil(clock.waited(b, now: 112), "live rows do not spin")
        clock.update([row(a, .reconnecting(for: 1)), row(b, .live(link: .usb))], now: 120)
        XCTAssertEqual(clock.waited(a, now: 131), 31, "Connecting → Reconnecting keeps one clock")
        clock.update([row(a, .live(link: .usb))], now: 132)
        XCTAssertNil(clock.waited(a, now: 140))
        clock.update([row(a, nil)], now: 150)
        XCTAssertEqual(clock.waited(a, now: 151), 1, "a new spin starts a new clock")
    }

    func testHintOnlyAfterThirtySecondsAndPerPath() {
        XCTAssertNil(ConnectingClock.hint(path: .usb, waited: 29.9))
        let paths: [TransportPath?] = [.usb, .simulator, .lan, .relay, nil]
        let hints = paths.compactMap { ConnectingClock.hint(path: $0, waited: 30) }
        XCTAssertEqual(hints.count, 5)
        XCTAssertEqual(Set(hints).count, 5, "a reason that fits the path")
    }

    /// §8 relay policy: wss anywhere, ws only on loopback / a private network (same rule on the SDK).
    func testRelayURLPolicy() {
        let ok = ["wss://relay.example.com:443", "wss://8.8.8.8", "ws://127.0.0.1:51820", "ws://localhost:1",
                  "ws://192.168.1.20:51820", "ws://10.0.0.5", "ws://172.20.1.1", "ws://169.254.3.4",
                  "ws://100.100.1.1", "ws://mac-mini.local:51820", "ws://[::1]:51820", "ws://[fd12::1]:1",
                  "ws://[fe80::1]:1"]
        let bad = ["ws://relay.example.com:51820", "ws://8.8.8.8", "ws://172.32.0.1", "ws://192.169.0.1",
                   "ws://[2001:db8::1]:1", "http://192.168.1.2", "wss://", "ws://local", "ws://10.0.0"]
        for s in ok { XCTAssertTrue(SessionCrypto.isAllowedRelay(URL(string: s)!), s) }
        for s in bad { XCTAssertFalse(URL(string: s).map(SessionCrypto.isAllowedRelay) ?? false, s) }
        XCTAssertTrue(RelayHub.isRelayURL(URL(string: "ws://192.168.0.2:1")!))
        XCTAssertFalse(RelayHub.isRelayURL(URL(string: "ws://example.com:1")!))
    }

    /// AC-31: the toolbar chip and the picker row stop spinning silently after 30 s.
    func testStalledChipSaysWhyAfterThirtySeconds() {
        let reconnecting = ConnectionChipModel.make(liveness: .reconnecting(for: 4), activePath: nil, now: 0)
        XCTAssertEqual(reconnecting.stalled(path: .usb, waited: 29), reconnecting, "still trying, still spinning")
        XCTAssertEqual(reconnecting.stalled(path: .usb, waited: nil), reconnecting)

        let stalled = reconnecting.stalled(path: .usb, waited: 45)
        XCTAssertEqual(stalled.tone, .warning)
        XCTAssertNotEqual(stalled.glyph, .spinner)
        XCTAssertEqual(stalled.detail, "No answer · \(ConnectionFormat.short(45))")
        XCTAssertEqual(stalled.reason, ConnectingClock.hint(path: .usb, waited: 45))
        XCTAssertTrue(stalled.accessibilityValue.contains(stalled.reason!))

        let firstDial = ConnectionChipModel.make(liveness: nil, activePath: .lan, now: 0)
        XCTAssertEqual(firstDial.stalled(path: .lan, waited: 30).reason, ConnectingClock.hint(path: .lan, waited: 30))

        let live = ConnectionChipModel.make(liveness: .live(link: .usb), activePath: .usb, now: 0)
        XCTAssertEqual(live.stalled(path: .usb, waited: 300), live, "only a spinning chip can stall")
        let gone = ConnectionChipModel.make(liveness: .disconnected(.cableUnplugged), activePath: nil, now: 0)
        XCTAssertEqual(gone.stalled(path: .usb, waited: 300), gone)
        XCTAssertEqual(gone.detail, DisconnectReason.cableUnplugged.displayTitle, "a failure already says why")
    }

    // MARK: Connection Health banners (§3.4)

    private func snap(_ id: UUID, _ liveness: LivenessState?, path: TransportPath, paired: Bool) -> DeviceDirectory.Snapshot {
        .init(deviceId: id, name: "Dev iPhone", helloAck: nil, liveness: liveness, activePath: nil,
              paths: [path], paired: paired)
    }

    func testHealthBannersMostUrgentFirst() {
        let lan = UUID(), skew = UUID(), usb = UUID()
        let rows = DevicePickerModel.rows([
            snap(usb, .live(link: .usb), path: .usb, paired: true),
            snap(lan, .disconnected(.pairRequired), path: .lan, paired: false),
            snap(skew, .disconnected(.clockSkew), path: .simulator, paired: true),
        ], now: 0)
        XCTAssertEqual(HealthBanner.make(rows: rows, untrustedUSB: 1),
                       [.untrustedUSB, .needsPairing(lan), .clockSkew(skew)])
        XCTAssertEqual(HealthBanner.make(rows: [rows[0]], untrustedUSB: 0), [])
        XCTAssertEqual(rows.map(\.paired), [true, false, true])
        XCTAssertEqual(rows[1].liveness, .disconnected(.pairRequired))
    }

    func testPairedUsbOnlyDeviceNeverAsksForQR() {
        let rows = DevicePickerModel.rows([snap(UUID(), nil, path: .usb, paired: false)], now: 0)
        XCTAssertFalse(rows[0].needsPairing, "USB pairs in-band")
        XCTAssertEqual(HealthBanner.make(rows: rows, untrustedUSB: 0), [])
    }
}
