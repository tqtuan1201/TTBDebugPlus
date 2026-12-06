//
//  WSLinkTests.swift
//  DebugCoreTests — PROTOCOL.md §2.1 / AC-11: WebSocket link, Mac-side ping, pongAge
//

import Foundation
import Network
import XCTest
@testable import DebugCore

final class WSLinkTests: XCTestCase {
    private var server: WSEchoServer?
    private var link: WSLink?
    private let lock = NSLock()
    private var states: [WSLink.State] = []
    private var messages: [Data] = []

    override func tearDown() {
        link?.cancel()
        server?.stop()
    }

    private func makeLink(port: UInt16, ping: TimeInterval = 1, connectTimeout: TimeInterval = 3) -> WSLink {
        var config = WSLink.Config()
        config.pingInterval = ping
        config.connectTimeout = connectTimeout
        let link = WSLink(loopbackPort: port, config: config)
        link.onState = { [unowned self] s in lock.withLock { states.append(s) } }
        link.onMessage = { [unowned self] d in lock.withLock { messages.append(d) } }
        self.link = link
        return link
    }

    private var lastState: WSLink.State? { lock.withLock { states.last } }
    private var received: [Data] { lock.withLock { messages } }

    private func connected(autoReplyPing: Bool = true, ping: TimeInterval = 1) throws -> WSLink {
        let server = try WSEchoServer(autoReplyPing: autoReplyPing)
        self.server = server
        let link = makeLink(port: try server.start(), ping: ping)
        link.start()
        eventually("ready") { link.state == .ready }
        return link
    }

    func testConnectsSendsAndReceivesBinaryWithCompletion() throws {
        let link = try connected()
        XCTAssertEqual(lock.withLock { states }, [.connecting, .ready])

        let done = expectation(description: "send completion")
        let big = Self.payload(1_000_000, seed: 3)
        link.send(Data("hello".utf8))
        link.send(big) { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        eventually("echoes") { received.count == 2 }
        XCTAssertEqual(received, [Data("hello".utf8), big], "one message = one envelope, in order")
    }

    func testPingKeepsPongAgeFreshAndMeasuresRTT() throws {
        let link = try connected(autoReplyPing: true, ping: 0.1)
        eventually("first pong") { link.lastRTT != nil }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThan(link.pongAge, 0.35, "pongs arrive every ~0.1 s")
        XCTAssertLessThan(try XCTUnwrap(link.lastRTT), 0.1, "loopback round trip")
    }

    /// AC-11: a device stopped at a breakpoint keeps TCP open but never answers pings.
    /// `pongAge` grows, the link stays `.ready`, and traffic resumes without a reconnect.
    func testMissingPongsNeverCloseTheLink() throws {
        let link = try connected(autoReplyPing: false, ping: 0.1)
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertNil(link.lastRTT)
        XCTAssertGreaterThan(link.pongAge, 0.6)
        XCTAssertEqual(link.state, .ready, "a stale pong is LivenessEvaluator's call, not the link's")

        link.send(Data([1, 2, 3]))
        eventually("echo after silence") { received == [Data([1, 2, 3])] }
        XCTAssertEqual(lock.withLock { states }, [.connecting, .ready], "no reconnect")
    }

    func testPongAgeIsZeroBeforeReady() throws {
        let link = makeLink(port: 1)
        XCTAssertEqual(link.pongAge, 0)
        XCTAssertNil(link.lastRTT)
        XCTAssertEqual(link.state, .idle)
    }

    func testSendBeforeReadyFails() {
        let link = makeLink(port: 1)
        let done = expectation(description: "notReady")
        link.send(Data([0])) { error in
            XCTAssertEqual(error, .notReady)
            done.fulfill()
        }
        wait(for: [done], timeout: 1)
    }

    func testRefusedPortClosesAsAppExited() throws {
        // Grab a free port, then close it so nothing listens there.
        let probe = try WSEchoServer()
        let port = try probe.start()
        probe.stop()
        Thread.sleep(forTimeInterval: 0.1)

        let link = makeLink(port: port, connectTimeout: 2)
        link.start()
        eventually("closed") { if case .closed = link.state { return true } else { return false } }
        guard case .closed(let reason) = link.state else { return XCTFail() }
        XCTAssertEqual(reason, .failed(posix: ECONNREFUSED))
        XCTAssertEqual(reason.disconnectHint, .appExited)
    }

    func testServerCloseFrameIsPeerClosed() throws {
        let link = try connected()
        server?.closeAll()
        eventually("peer closed") { link.state == .closed(.peerClosed) }
        XCTAssertEqual(WSLink.CloseReason.peerClosed.disconnectHint, .appExited)
    }

    func testServerResetClosesTheLink() throws {
        let link = try connected()
        server?.resetAll()
        eventually("closed after reset") { if case .closed = link.state { return true } else { return false } }
        guard case .closed(let reason) = link.state else { return XCTFail() }
        XCTAssertNotEqual(reason, .cancelled)
        XCTAssertEqual(reason.disconnectHint, .appExited, "\(reason)")
    }

    func testCancelIsReportedOnceAndStopsPinging() throws {
        let link = try connected(ping: 0.05)
        link.cancel()
        eventually("cancelled") { link.state == .closed(.cancelled) }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(lock.withLock { states }, [.connecting, .ready, .closed(.cancelled)])
        XCTAssertEqual(link.pongAge, 0)
        XCTAssertNil(WSLink.CloseReason.cancelled.disconnectHint)
    }

    func testDisconnectHints() {
        XCTAssertEqual(WSLink.CloseReason.failed(posix: ECONNRESET).disconnectHint, .appExited)
        XCTAssertEqual(WSLink.CloseReason.failed(posix: ETIMEDOUT).disconnectHint, .noResponse)
        XCTAssertEqual(WSLink.CloseReason.failed(posix: nil).disconnectHint, .noResponse)
        XCTAssertEqual(WSLink.CloseReason.connectTimeout.disconnectHint, .noResponse)
    }
}
