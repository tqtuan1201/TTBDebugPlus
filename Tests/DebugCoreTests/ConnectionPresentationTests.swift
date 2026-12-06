//
//  ConnectionPresentationTests.swift
//  D1 (AC-29): toolbar chip states and device picker merge rules.
//

import XCTest
@testable import DebugCore

final class ConnectionPresentationTests: XCTestCase {

    // MARK: Chip — the six states (7-DESIGN-AUDIT §3.1)

    func testLiveShowsDotAndPathFromLink() {
        let m = ConnectionChipModel.make(liveness: .live(link: .usb), activePath: .lan, now: 0)
        XCTAssertEqual(m.kind, .live)
        XCTAssertEqual(m.tone, .success)
        XCTAssertEqual(m.glyph, .dot)
        XCTAssertEqual(m.text, "Live")
        XCTAssertEqual(m.path, .usb, "the live link wins over the directory's path")
        XCTAssertEqual(m.accessibilityValue, "Live over USB")
    }

    func testLiveWithoutLinkFallsBackToActivePath() {
        let m = ConnectionChipModel.make(liveness: .live(link: nil), activePath: .relay, now: 0)
        XCTAssertEqual(m.path, .relay)
        XCTAssertEqual(m.accessibilityValue, "Live over Relay")
    }

    func testBackgroundCountsFromSinceStamp() {
        let m = ConnectionChipModel.make(liveness: .background(since: 100), activePath: .usb, now: 225)
        XCTAssertEqual(m.tone, .info)
        XCTAssertEqual(m.glyph, .symbol("moon.fill"))
        XCTAssertEqual(m.text, "App in background · 2m")
        XCTAssertEqual(m.accessibilityValue, "App in background, 2 minutes")
        XCTAssertNil(m.path)

        let unknown = ConnectionChipModel.make(liveness: .background(since: nil), activePath: nil, now: 5)
        XCTAssertEqual(unknown.text, "App in background")
        XCTAssertEqual(unknown.accessibilityValue, "App in background")
        XCTAssertNil(unknown.countsFrom)
    }

    /// F2 #7 on a real device: nothing arrives from a suspended app, so a chip made once read
    /// "26s" after 5 minutes. The chip keeps its stamp and the view re-reads it on a clock.
    func testBackgroundChipCountsOnWithoutNewSnapshots() {
        let m = ConnectionChipModel.make(liveness: .background(since: 100), activePath: .usb, now: 126)
        XCTAssertEqual(m.countsFrom, 100)
        XCTAssertEqual(m.text, "App in background · 26s")
        XCTAssertEqual(m.at(now: 400).text, "App in background · 5m")
        XCTAssertEqual(m.at(now: 400).accessibilityValue, "App in background, 5 minutes")
        XCTAssertEqual(m.at(now: 400).kind, .background)

        let live = ConnectionChipModel.make(liveness: .live(link: .usb), activePath: .usb, now: 0)
        XCTAssertNil(live.countsFrom, "only Background counts: no clock in any other state")
        XCTAssertEqual(live.at(now: 999), live)
        let paused = ConnectionChipModel.make(liveness: .paused(for: 3), activePath: .usb, now: 0)
        XCTAssertNil(paused.countsFrom)
    }

    func testNextChangeRedrawsOnlyWhenTheTextChanges() {
        XCTAssertEqual(ConnectionFormat.nextChange(after: 0), 1, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: 12.25), 0.75, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: 59.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: 60), 60, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: 125), 55, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: 3700), 3500, accuracy: 1e-9)
        XCTAssertEqual(ConnectionFormat.nextChange(after: -3), 1, accuracy: 1e-9)
    }

    func testHangShowsLag() {
        let m = ConnectionChipModel.make(liveness: .hang(lagMs: 812), activePath: .usb, now: 0)
        XCTAssertEqual(m.tone, .warning)
        XCTAssertEqual(m.glyph, .symbol("exclamationmark.triangle.fill"))
        XCTAssertEqual(m.text, "Main thread hang · 812 ms")
        XCTAssertEqual(m.accessibilityValue, "Main thread hang, 812 milliseconds")
    }

    func testPausedHintsBreakpoint() {
        let m = ConnectionChipModel.make(liveness: .paused(for: 12.7), activePath: .usb, now: 0)
        XCTAssertEqual(m.tone, .warning)
        XCTAssertEqual(m.glyph, .symbol("pause.circle.fill"))
        XCTAssertEqual(m.text, "Paused · Breakpoint? · 12s")
        XCTAssertEqual(m.accessibilityValue, "Paused, likely at a breakpoint, 12 seconds")
    }

    func testReconnectingUsesSpinnerAndCountsUp() {
        let m = ConnectionChipModel.make(liveness: .reconnecting(for: 4), activePath: .usb, now: 0)
        XCTAssertEqual(m.tone, .neutral)
        XCTAssertEqual(m.glyph, .spinner)
        XCTAssertEqual(m.text, "Reconnecting · 4s")
        XCTAssertEqual(m.accessibilityValue, "Reconnecting, 4 seconds")
    }

    func testDisconnectedShowsReason() {
        let m = ConnectionChipModel.make(liveness: .disconnected(.appExited), activePath: .usb, now: 0)
        XCTAssertEqual(m.tone, .error)
        XCTAssertEqual(m.glyph, .symbol("xmark.circle.fill"))
        XCTAssertEqual(m.text, "Disconnected · App exited")
        XCTAssertEqual(m.accessibilityValue, "Disconnected, app exited")
    }

    func testEveryKindHasADistinctToneGlyphPair() {
        let states: [LivenessState] = [.live(link: .usb), .background(since: 0), .hang(lagMs: 600),
                                       .paused(for: 4), .reconnecting(for: 1), .disconnected(.noResponse)]
        let models = states.map { ConnectionChipModel.make(liveness: $0, activePath: .usb, now: 10) }
        XCTAssertEqual(Set(models.compactMap(\.kind)), Set(LivenessState.Kind.allCases))
        XCTAssertEqual(Set(models.map { "\($0.tone)-\($0.glyph)" }).count, 6)
        XCTAssertTrue(models.allSatisfy { !$0.accessibilityValue.isEmpty })
    }

    func testLongestTextStaysShort() {
        let reasons: [DisconnectReason] = [.appExited, .cableUnplugged, .macAsleep, .stopped, .pairRequired,
                                           .clockSkew, .authFailed, .protoMismatch, .noResponse]
        for r in reasons {
            let text = ConnectionChipModel.make(liveness: .disconnected(r), activePath: nil, now: 0).text
            XCTAssertLessThanOrEqual(text.count, 40, text) // fits the 260 pt chip at badge size
        }
    }

    func testFirstDialShowsConnecting() {
        let m = ConnectionChipModel.make(liveness: nil, activePath: .simulator, now: 0)
        XCTAssertNil(m.kind)
        XCTAssertEqual(m.glyph, .spinner)
        XCTAssertEqual(m.text, "Connecting")
    }

    // MARK: Formatting

    func testDurations() {
        XCTAssertEqual(ConnectionFormat.short(-3), "0s")
        XCTAssertEqual(ConnectionFormat.short(59.9), "59s")
        XCTAssertEqual(ConnectionFormat.short(60), "1m")
        XCTAssertEqual(ConnectionFormat.short(7200), "2h")
        XCTAssertEqual(ConnectionFormat.spoken(1), "1 second")
        XCTAssertEqual(ConnectionFormat.spoken(61), "1 minute")
        XCTAssertEqual(ConnectionFormat.spoken(7300), "2 hours")
    }

    func testMiddleTruncation() {
        XCTAssertEqual(ConnectionFormat.middleTruncated("Dev iPhone"), "Dev iPhone")
        let long = String(repeating: "a", count: 30) + String(repeating: "b", count: 30)
        let cut = ConnectionFormat.middleTruncated(long)
        XCTAssertEqual(cut.count, 40)
        XCTAssertTrue(cut.hasPrefix("aaaa") && cut.hasSuffix("bbbb") && cut.contains("…"))
    }

    // MARK: Picker (7-DESIGN-AUDIT §3.2)

    private func snap(_ id: UUID, _ name: String, live: LivenessState? = .live(link: nil),
                      active: TransportPath?, paths: [TransportPath], paired: Bool = true,
                      os: String? = nil) -> DeviceDirectory.Snapshot {
        let ack = os.map {
            Wire.HelloAck(appInfo: .init(build: "1", bundleId: "x", version: "1"), deviceId: id, deviceName: name,
                          isSimulator: false, model: "iPhone", needsPair: nil, nonceD: Data(count: 16), osVersion: $0,
                          pid: 1, prevSessionId: nil, sessionId: UUID(), simUDID: nil)
        }
        return .init(deviceId: id, name: name, helloAck: ack, liveness: live, activePath: active, paths: paths, paired: paired)
    }

    func testOneDeviceOnTwoPathsIsOneRowWithBestPath() {
        let id = UUID()
        let rows = DevicePickerModel.rows([
            snap(id, "Dev iPhone", live: .reconnecting(for: 2), active: .lan, paths: [.lan]),
            snap(id, "Dev iPhone", active: .usb, paths: [.usb], os: "18.2"),
        ], now: 0)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].path, .usb)
        XCTAssertEqual(rows[0].paths, [.usb, .lan])
        XCTAssertEqual(rows[0].chip.kind, .live, "chip of the active (best) path")
        XCTAssertEqual(rows[0].osText, "iOS 18.2")
    }

    func testPathPriorityUsbSimLanRelay() {
        let id = UUID()
        let rows = DevicePickerModel.rows([
            snap(id, "Dev iPhone", active: nil, paths: [.relay]),
            snap(id, "Dev iPhone", active: nil, paths: [.lan]),
            snap(id, "Dev iPhone", active: nil, paths: [.simulator]),
        ], now: 0)
        XCTAssertEqual(rows.map(\.path), [.simulator])
        XCTAssertEqual(rows[0].paths, [.simulator, .lan, .relay])
    }

    func testUnpairedLanDeviceNeedsPairing() {
        let rows = DevicePickerModel.rows([
            snap(UUID(), "LAN phone", live: nil, active: nil, paths: [.lan], paired: false),
            snap(UUID(), "USB phone", active: .usb, paths: [.usb], paired: false),
        ], now: 0)
        XCTAssertEqual(rows.map(\.needsPairing), [true, false], "USB/Simulator pair in-band")
    }

    func testShortcutsStopAtNine() {
        let rows = DevicePickerModel.rows((0 ..< 11).map { snap(UUID(), "Sim \($0)", active: .simulator, paths: [.simulator]) }, now: 0)
        XCTAssertEqual(rows.map(\.shortcut), [1, 2, 3, 4, 5, 6, 7, 8, 9, nil, nil])
        XCTAssertEqual(rows.map(\.name), (0 ..< 11).map { "Sim \($0)" }, "input order kept")
    }

    func testHelloAckNameWinsAndIsTruncated() {
        let longName = "Dev iPhone " + String(repeating: "x", count: 50)
        let rows = DevicePickerModel.rows([snap(UUID(), "iPhone (USB)", active: .usb, paths: [.usb], os: "18.0")
            .with { $0.helloAck?.deviceName = longName }], now: 0)
        XCTAssertEqual(rows[0].name.count, 40)
        XCTAssertTrue(rows[0].name.hasPrefix("Dev iPhone"))
    }

    func testSelection() {
        let a = UUID(), b = UUID()
        let one = DevicePickerModel.rows([snap(a, "A", active: .usb, paths: [.usb])], now: 0)
        let two = DevicePickerModel.rows([snap(a, "A", active: .usb, paths: [.usb]),
                                          snap(b, "B", active: .simulator, paths: [.simulator])], now: 0)
        XCTAssertEqual(DevicePickerModel.selection(current: nil, rows: one), a, "one device: auto-selected")
        XCTAssertNil(DevicePickerModel.selection(current: nil, rows: two))
        XCTAssertEqual(DevicePickerModel.selection(current: b, rows: two), b)
        XCTAssertEqual(DevicePickerModel.selection(current: b, rows: one), a, "gone: fall back to the lone device")
        XCTAssertNil(DevicePickerModel.selection(current: a, rows: []))
    }
}

private extension DeviceDirectory.Snapshot {
    func with(_ change: (inout Self) -> Void) -> Self { var c = self; change(&c); return c }
}
