//
//  LivenessEvaluatorTests.swift
//  DebugCoreTests — 2-TECH_DESIGN.md §5, AC-15
//

import XCTest
@testable import DebugCore

final class LivenessEvaluatorTests: XCTestCase {
    private func eval(_ build: (inout LivenessInput) -> Void) -> LivenessState {
        var i = LivenessInput()
        build(&i)
        return LivenessEvaluator.evaluate(i)
    }

    func testLiveByDefault() {
        XCTAssertEqual(eval { $0.link = .usb }, .live(link: .usb))
    }

    func testPausedWhenBothSignalsStale() {
        XCTAssertEqual(eval { $0.pongAge = 4; $0.heartbeatAge = 5 }, .paused(for: 5))
        // Only one stale signal is not enough.
        XCTAssertEqual(eval { $0.pongAge = 4; $0.heartbeatAge = 1 }.kind, .live)
        XCTAssertEqual(eval { $0.pongAge = 1; $0.heartbeatAge = 4 }.kind, .live)
    }

    func testMainHangWhenLagOver500() {
        XCTAssertEqual(eval { $0.mainLagMs = 501 }, .hang(lagMs: 501))
        XCTAssertEqual(eval { $0.mainLagMs = 500 }.kind, .live)
        // A stale heartbeat cannot report a hang.
        XCTAssertEqual(eval { $0.mainLagMs = 900; $0.heartbeatAge = 4 }.kind, .live)
    }

    func testBackgroundNotReconnecting() {
        XCTAssertEqual(eval { $0.appState = .background; $0.backgroundSince = 10 }, .background(since: 10))
        // App suspended: it said bye(suspended) and the socket dropped → Background, not Reconnecting.
        XCTAssertEqual(eval { $0.lastBye = .suspended; $0.transportFailed = true; $0.reconnectElapsed = 50 }.kind, .background)
        // Background wins over stale signals (no heartbeats while suspended).
        XCTAssertEqual(eval { $0.appState = .background; $0.pongAge = 10; $0.heartbeatAge = 10 }.kind, .background)
    }

    func testReconnectingThenDisconnectedAfter30s() {
        XCTAssertEqual(eval { $0.transportFailed = true; $0.reconnectElapsed = 2 }, .reconnecting(for: 2))
        XCTAssertEqual(eval { $0.transportFailed = true; $0.reconnectElapsed = 30 }, .reconnecting(for: 30))
        XCTAssertEqual(eval { $0.transportFailed = true; $0.reconnectElapsed = 31 }, .disconnected(.noResponse))
        XCTAssertEqual(eval { $0.transportFailed = true; $0.reconnectElapsed = 31; $0.failureReason = .appExited },
                       .disconnected(.appExited))
    }

    func testNoReconnectingBeyond30s() {
        for t in stride(from: 30.5, through: 600, by: 10) {
            XCTAssertEqual(eval { $0.transportFailed = true; $0.reconnectElapsed = t }.kind, .disconnected, "\(t)")
        }
    }

    func testFatalByeDisconnectsImmediately() {
        for reason in Wire.Bye.Reason.allCases where reason.isFatal {
            let s = eval { $0.lastBye = reason }
            XCTAssertEqual(s.kind, .disconnected, reason.rawValue)
            XCTAssertFalse(s.shouldRetry)
        }
        XCTAssertEqual(eval { $0.lastBye = .busy }.kind, .live)
        XCTAssertEqual(eval { $0.lastBye = .badSession; $0.transportFailed = true }.kind, .reconnecting)
    }

    func testCableUnplugged() {
        XCTAssertEqual(eval { $0.usbDetachedNoOtherPath = true }, .disconnected(.cableUnplugged))
    }

    /// Table: every combination maps to exactly one state, following the §5 order.
    func testTable() {
        struct Row { var name: String; var input: LivenessInput; var expect: LivenessState.Kind }
        func input(_ b: (inout LivenessInput) -> Void) -> LivenessInput { var i = LivenessInput(); b(&i); return i }
        let rows: [Row] = [
            Row(name: "live", input: input { _ in }, expect: .live),
            Row(name: "inactive is live", input: input { $0.appState = .inactive }, expect: .live),
            Row(name: "bg", input: input { $0.appState = .background }, expect: .background),
            Row(name: "bye suspended", input: input { $0.lastBye = .suspended }, expect: .background),
            Row(name: "hang", input: input { $0.mainLagMs = 2000 }, expect: .hang),
            Row(name: "paused", input: input { $0.pongAge = 3.1; $0.heartbeatAge = 3.1 }, expect: .paused),
            Row(name: "paused beats hang", input: input { $0.pongAge = 9; $0.heartbeatAge = 9; $0.mainLagMs = 900 }, expect: .paused),
            Row(name: "reconnecting beats bg", input: input { $0.transportFailed = true; $0.appState = .background }, expect: .reconnecting),
            Row(name: "reconnecting beats paused", input: input { $0.transportFailed = true; $0.pongAge = 9; $0.heartbeatAge = 9 }, expect: .reconnecting),
            Row(name: "unplugged beats reconnecting", input: input { $0.transportFailed = true; $0.usbDetachedNoOtherPath = true }, expect: .disconnected),
            Row(name: "fatal bye beats suspended path", input: input { $0.lastBye = .pairRequired; $0.transportFailed = true }, expect: .disconnected),
            Row(name: "timeout", input: input { $0.transportFailed = true; $0.reconnectElapsed = 45 }, expect: .disconnected),
        ]
        for r in rows { XCTAssertEqual(LivenessEvaluator.evaluate(r.input).kind, r.expect, r.name) }

        // All six kinds are reachable.
        XCTAssertEqual(Set(rows.map(\.expect)), Set(LivenessState.Kind.allCases))
    }

    func testChipTitles() {
        XCTAssertEqual(LivenessState.live(link: nil).displayTitle, "Live")
        XCTAssertEqual(LivenessState.background(since: nil).displayTitle, "App in background")
        XCTAssertEqual(LivenessState.hang(lagMs: 600).displayTitle, "Main thread hang")
        XCTAssertEqual(LivenessState.paused(for: 4).displayTitle, "Paused")
        XCTAssertEqual(LivenessState.reconnecting(for: 1).displayTitle, "Reconnecting")
        XCTAssertEqual(LivenessState.disconnected(.appExited).displayTitle, "Disconnected")
        XCTAssertEqual(DisconnectReason.appExited.displayTitle, "App exited")
        XCTAssertEqual(DisconnectReason.cableUnplugged.displayTitle, "Cable unplugged")
        XCTAssertEqual(DisconnectReason.macAsleep.displayTitle, "Mac asleep")
    }
}
