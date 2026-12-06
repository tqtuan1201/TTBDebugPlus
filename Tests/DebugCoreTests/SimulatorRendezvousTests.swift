//
//  SimulatorRendezvousTests.swift
//  DebugCoreTests — 2-TECH_DESIGN.md §2.3 / PROTOCOL.md §2.2 (AC-5, AC-6, EC-10)
//

import Foundation
import Network
import XCTest
@testable import DebugCore

final class SimulatorRendezvousTests: XCTestCase {
    private var folder: URL!
    private var watcher: SimulatorRendezvous?
    private let lock = NSLock()
    private var events: [SimulatorRendezvous.Event] = []
    private var scans: [[UInt16]] = []
    private var deadPids: Set<Int32> = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rendezvous-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        watcher?.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeWatcher(_ config: SimulatorRendezvous.Config = .init()) -> SimulatorRendezvous {
        let w = SimulatorRendezvous(folder: folder, config: config) { [unowned self] pid in
            lock.withLock { !deadPids.contains(pid) }
        }
        w.onEvent = { [unowned self] e in lock.withLock { events.append(e) } }
        w.onScanResult = { [unowned self] p in lock.withLock { scans.append(p) } }
        watcher = w
        return w
    }

    private var seen: [SimulatorRendezvous.Event] { lock.withLock { events } }
    private var scanResults: [[UInt16]] { lock.withLock { scans } }

    private func rendezvous(udid: String, pid: Int32, port: UInt16, name: String = "iPhone 17 Pro Max") -> Wire.Rendezvous {
        Wire.Rendezvous(bundleId: "vn.example.app", deviceId: UUID(), pid: pid, port: port, protoVer: 1,
                        simName: name, simUDID: udid, ts: 1_796_196_754_413)
    }

    /// Atomic write, as the device does it (temp file + rename → two folder events).
    @discardableResult
    private func write(_ r: Wire.Rendezvous) throws -> String {
        let name = Wire.Rendezvous.fileName(simUDID: r.simUDID, pid: r.pid)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try enc.encode(r).write(to: folder.appendingPathComponent(name), options: .atomic)
        return name
    }

    // MARK: Watching

    func testExistingFileIsFoundOnStart() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let r = rendezvous(udid: "A1E0", pid: 100, port: 47810)
        let name = try write(r)
        makeWatcher().start()
        eventually("found") { seen == [.found(.init(fileName: name, rendezvous: r))] }
    }

    func testStartCreatesTheFolder() {
        makeWatcher().start()
        eventually("folder exists") { FileManager.default.fileExists(atPath: folder.path) }
    }

    /// One atomic write sends two directory events; the debounce turns them into one `found`.
    func testAtomicWriteIsDebouncedIntoOneEvent() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let r = rendezvous(udid: "A1E0", pid: 100, port: 47810)
        try write(r)
        eventually("found") { !seen.isEmpty }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(seen.count, 1, "\(seen)")
        XCTAssertEqual(w.entries.map(\.rendezvous), [r])
    }

    /// AC-6: three Simulators (and two apps in one) are separate rows, keyed by file name.
    func testEachProcessIsItsOwnRow() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let rs = [rendezvous(udid: "AAAA", pid: 101, port: 47810, name: "iPhone 17"),
                  rendezvous(udid: "BBBB", pid: 202, port: 47811, name: "iPhone 16"),
                  rendezvous(udid: "CCCC", pid: 303, port: 47812, name: "iPad Pro"),
                  rendezvous(udid: "CCCC", pid: 304, port: 47813, name: "iPad Pro")]
        for r in rs { try write(r) }
        eventually("four rows") { w.entries.count == 4 }
        XCTAssertEqual(Set(w.entries.map(\.rendezvous.port)), [47810, 47811, 47812, 47813])
        XCTAssertEqual(Set(w.entries.map(\.fileName)).count, 4)
    }

    func testRewriteWithNewPortIsAnUpdate() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        var r = rendezvous(udid: "A1E0", pid: 100, port: 47810)
        let name = try write(r)
        eventually("found") { seen.count == 1 }
        r.port = 47811
        try write(r)
        eventually("updated") { seen.count == 2 }
        XCTAssertEqual(seen.last, .updated(.init(fileName: name, rendezvous: r)))
    }

    func testRemovedFileIsLost() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let name = try write(rendezvous(udid: "A1E0", pid: 100, port: 47810))
        eventually("found") { seen.count == 1 }
        try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        eventually("lost") { seen.last == .lost(fileName: name) }
        XCTAssertTrue(w.entries.isEmpty)
    }

    /// PROTOCOL §2.2: a file whose pid is gone (app killed) is deleted by the Mac, never shown.
    func testOrphanFileIsDeletedAndNotReported() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.withLock { _ = deadPids.insert(999) }
        let orphan = try write(rendezvous(udid: "DEAD", pid: 999, port: 47810))
        let live = rendezvous(udid: "A1E0", pid: 100, port: 47811)
        let liveName = try write(live)
        makeWatcher().start()
        eventually("orphan deleted") { !FileManager.default.fileExists(atPath: folder.appendingPathComponent(orphan).path) }
        eventually("live found") { seen == [.found(.init(fileName: liveName, rendezvous: live))] }
    }

    /// The app is killed while its row is shown: the next folder event drops the row and the file.
    func testRowDisappearsWhenPidDiesAndFolderChanges() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let name = try write(rendezvous(udid: "A1E0", pid: 100, port: 47810))
        eventually("found") { seen.count == 1 }
        lock.withLock { _ = deadPids.insert(100) }
        w.rescan()
        eventually("lost") { seen.last == .lost(fileName: name) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
    }

    /// F2 matrix #8: an app relaunched in the same Simulator (new pid) — the new file is
    /// reported before the old one is lost, so the Mac dials the new path first.
    func testRelaunchReportsNewFileBeforeLosingOldOne() throws {
        let w = makeWatcher()
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let oldName = try write(rendezvous(udid: "A1E0", pid: 100, port: 47810))
        eventually("found") { seen.count == 1 }
        lock.withLock { _ = deadPids.insert(100) }
        let next = rendezvous(udid: "A1E0", pid: 101, port: 47811)
        let newName = try write(next)
        eventually("relaunch") { seen.count == 3 }
        XCTAssertEqual(Array(seen.dropFirst()), [.found(.init(fileName: newName, rendezvous: next)), .lost(fileName: oldName)])
    }

    /// `simctl terminate` leaves the file and the folder never changes: a dropped link asks
    /// for a re-read, which finds the pid gone (F2 matrix #8).
    func testLinkDroppedFindsLeftoverFileOfDeadApp() throws {
        var config = SimulatorRendezvous.Config()
        config.dropRescanDelays = [0.05, 0.2]
        let w = makeWatcher(config)
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        let name = try write(rendezvous(udid: "A1E0", pid: 100, port: 47810))
        eventually("found") { seen.count == 1 }
        w.linkDropped()  // pid still alive at the first try
        Thread.sleep(forTimeInterval: 0.1)
        lock.withLock { _ = deadPids.insert(100) }
        eventually("lost") { seen.count == 2 }
        XCTAssertEqual(seen.last, .lost(fileName: name))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
    }

    func testBrokenAndForeignFilesAreIgnored() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: folder.appendingPathComponent("X-1.json"))
        try Data("hello".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        let w = makeWatcher()
        w.start()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(seen.isEmpty)
        XCTAssertTrue(w.entries.isEmpty)
    }

    func testRealProcessCheck() {
        XCTAssertTrue(SimulatorRendezvous.processIsAlive(getpid()))
        XCTAssertTrue(SimulatorRendezvous.processIsAlive(1), "launchd: EPERM still means alive")
        XCTAssertFalse(SimulatorRendezvous.processIsAlive(0))
        XCTAssertFalse(SimulatorRendezvous.processIsAlive(Int32.max))
    }

    func testFileNameMatchesProtocol() {
        XCTAssertEqual(Wire.Rendezvous.fileName(simUDID: "A1E0", pid: 20648), "A1E0-20648.json")
        XCTAssertTrue(SimulatorRendezvous.defaultFolder.path.hasSuffix("Library/Application Support/TTBDebugPlus/Rendezvous"))
    }

    // MARK: Fallback scan (EC-10)

    /// A free loopback port nobody listens on.
    private func deadPort() throws -> UInt16 {
        let probe = try WSEchoServer()
        let port = try probe.start()
        probe.stop()
        Thread.sleep(forTimeInterval: 0.1)
        return port
    }

    func testProbeFindsOpenPortsOnly() throws {
        let server = try WSEchoServer()
        let open = try server.start()
        defer { server.stop() }
        let closed = try deadPort()
        let done = expectation(description: "probe")
        var result: [UInt16] = []
        SimulatorRendezvous.probe(ports: [closed, open], timeout: 0.3, queue: DispatchQueue(label: "probe")) {
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result, [open])
    }

    func testProbeOfNothingReturnsEmpty() {
        let done = expectation(description: "probe")
        SimulatorRendezvous.probe(ports: [], timeout: 0.3, queue: DispatchQueue(label: "probe")) {
            XCTAssertEqual($0, [])
            done.fulfill()
        }
        wait(for: [done], timeout: 1)
    }

    /// EC-10: no `SIMULATOR_HOST_HOME` → no file. Simulator.app launches, nothing shows up
    /// within the grace period, so the Mac scans the port range and finds the app.
    func testFallbackScanWhenNoFile() throws {
        let server = try WSEchoServer()
        let appPort = try server.start()
        defer { server.stop() }
        var config = SimulatorRendezvous.Config()
        config.scanPorts = [try deadPort(), appPort]
        config.launchGrace = 0.2
        let w = makeWatcher(config)
        w.start()
        w.simulatorDidLaunch()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(scanResults.isEmpty, "no scan before the grace period ends")
        eventually("scan") { !scanResults.isEmpty }
        XCTAssertEqual(scanResults, [[appPort]])

        // The probed WSLink reaches the app on the scanned port.
        let link = WSLink(loopbackPort: appPort)
        link.start()
        eventually("ready") { link.state == .ready }
        link.cancel()
    }

    func testNoScanWhenAFileShowsUpDuringGrace() throws {
        var config = SimulatorRendezvous.Config()
        config.scanPorts = [try deadPort()]
        config.launchGrace = 0.4
        let w = makeWatcher(config)
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        w.simulatorDidLaunch()
        try write(rendezvous(udid: "A1E0", pid: 100, port: 47810))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(scanResults.isEmpty)
    }

    func testPickerScanSkipsPortsCoveredByAFile() throws {
        let a = try WSEchoServer(), b = try WSEchoServer()
        let portA = try a.start(), portB = try b.start()
        defer { a.stop(); b.stop() }
        var config = SimulatorRendezvous.Config()
        config.scanPorts = [portA, portB]
        let w = makeWatcher(config)
        w.start()
        eventually("folder") { FileManager.default.fileExists(atPath: folder.path) }
        try write(rendezvous(udid: "A1E0", pid: 100, port: portA))
        eventually("found") { w.entries.count == 1 }
        w.pickerOpened()
        eventually("scan") { !scanResults.isEmpty }
        XCTAssertEqual(scanResults, [[portB]], "port A is already a rendezvous row")
    }

    /// AC-33: nothing scans on its own.
    func testIdleWatcherNeverScans() throws {
        var config = SimulatorRendezvous.Config()
        config.scanPorts = [try deadPort()]
        config.launchGrace = 0.1
        makeWatcher(config).start()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(scanResults.isEmpty)
    }
}

final class TransportPathTests: XCTestCase {
    func testPriorityOrder() {
        XCTAssertEqual(TransportPath.allCases.sorted(), [.usb, .simulator, .lan, .relay])
        XCTAssertEqual(TransportPath.best([.relay, .lan, .simulator]), .simulator)
        XCTAssertEqual(TransportPath.best([.lan, .usb]), .usb)
        XCTAssertNil(TransportPath.best([]))
        XCTAssertEqual(TransportPath.allCases.filter(\.isRemote), [.lan, .relay])
    }
}
