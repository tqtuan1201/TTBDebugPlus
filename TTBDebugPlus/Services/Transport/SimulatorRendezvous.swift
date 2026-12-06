//
//  SimulatorRendezvous.swift
//  DebugCore — 2-TECH_DESIGN.md §2.3, PROTOCOL.md §2.2: finding apps in the Simulator
//
//  Main path: each app process in a Simulator writes `<UDID>-<pid>.json` into
//  `~/Library/Application Support/TTBDebugPlus/Rendezvous/`. The Mac watches that folder
//  (a `DispatchSource` on the directory, no timer), debounces 100 ms (one atomic write =
//  two events), and deletes files whose pid is gone (`kill(pid, 0)` = ESRCH).
//
//  Fallback (EC-10): no `SIMULATOR_HOST_HOME` → no file. The Mac then probes
//  `127.0.0.1:47810…47825` in parallel (300 ms each), only when something asks for it:
//  Simulator.app launched and no file appeared within 5 s, or the picker opened.
//  Never on a timer (AC-33: idle 0% CPU).
//

import AppKit
import Foundation
import Network

/// State is confined to `queue`; `entries` is lock-protected for readers on other threads.
final class SimulatorRendezvous: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        /// `<simUDID>-<pid>.json` — the row key (AC-6: one row per app process).
        let fileName: String
        let rendezvous: Wire.Rendezvous
    }

    enum Event: Equatable, Sendable {
        case found(Entry)
        /// Same file, new content (the app's listener moved to another port).
        case updated(Entry)
        case lost(fileName: String)
    }

    struct Config: Sendable {
        var debounce: TimeInterval = 0.1
        /// PROTOCOL §2.1: the device tries this range before port 0.
        var scanPorts: [UInt16] = Array(47810 ... 47825)
        var probeTimeout: TimeInterval = 0.3
        /// After Simulator.app launches, scan if no file showed up by then.
        var launchGrace: TimeInterval = 5
        /// `linkDropped()` re-reads the folder after each of these delays. `simctl terminate`
        /// or a crash leaves the app's file behind and the folder never changes, so the dead-pid
        /// check only runs when asked. The pid can still be alive the instant the link drops,
        /// hence more than one try (F2 matrix #8).
        var dropRescanDelays: [TimeInterval] = [0.5, 2, 5]
    }

    static let simulatorBundleId = "com.apple.iphonesimulator"

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(Wire.Rendezvous.folder, isDirectory: true)
    }

    /// `kill(pid, 0)`: 0 or EPERM = alive, ESRCH = gone.
    static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno != ESRCH
    }

    var onEvent: ((Event) -> Void)?
    /// Ports that answered the fallback scan and are not covered by a rendezvous file.
    var onScanResult: (([UInt16]) -> Void)?

    let folder: URL
    let queue: DispatchQueue
    private let config: Config
    private let isAlive: (Int32) -> Bool

    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var graceCheck: DispatchWorkItem?
    private var dropChecks: [DispatchWorkItem] = []
    private var launchObserver: NSObjectProtocol?
    private var scanning = false
    private var rescanAfterScan = false
    private let lock = NSLock()
    private var known: [String: Entry] = [:]

    init(folder: URL = SimulatorRendezvous.defaultFolder, config: Config = Config(),
         queue: DispatchQueue = DispatchQueue(label: "ttb.sim-rendezvous"),
         isAlive: @escaping (Int32) -> Bool = SimulatorRendezvous.processIsAlive) {
        self.folder = folder
        self.config = config
        self.queue = queue
        self.isAlive = isAlive
    }

    deinit {
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        source?.cancel()
    }

    /// Current rows, sorted by file name.
    var entries: [Entry] { lock.withLock { known.values.sorted { $0.fileName < $1.fileName } } }

    // MARK: Watching

    /// Creates the folder if needed, reads what is there, then watches it.
    func start() {
        queue.async { self.startWatching() }
    }

    func stop() {
        queue.async {
            self.source?.cancel()
            self.source = nil
            self.pending?.cancel()
            self.graceCheck?.cancel()
            self.dropChecks.forEach { $0.cancel() }
            self.dropChecks = []
            if let o = self.launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
            self.launchObserver = nil
        }
    }

    /// Reads the folder now (e.g. after wake). Same diff as a watcher event.
    func rescan() {
        queue.async { self.scanFolder() }
    }

    /// A Simulator link dropped: re-read the folder a few times so a killed app's leftover
    /// file goes away and its row reads "App exited" (F2 matrix #8). Calls while a round is
    /// running are ignored, so a row that keeps reconnecting costs at most one round at a time.
    func linkDropped() {
        queue.async { [weak self] in
            guard let self, self.dropChecks.isEmpty else { return }
            let delays = self.config.dropRescanDelays
            self.dropChecks = delays.enumerated().map { i, delay in
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.scanFolder()
                    if i == delays.count - 1 { self.dropChecks = [] }
                }
                self.queue.asyncAfter(deadline: .now() + delay, execute: work)
                return work
            }
        }
    }

    private func startWatching() {
        guard source == nil else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return scanFolder() }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in self?.folderChanged(source.data) }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        scanFolder()
    }

    private func folderChanged(_ flags: DispatchSource.FileSystemEvent) {
        if flags.contains(.delete) || flags.contains(.rename) {
            // The folder itself went away: watch the new one.
            source?.cancel()
            source = nil
            return startWatching()
        }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scanFolder() }
        pending = work
        queue.asyncAfter(deadline: .now() + config.debounce, execute: work)
    }

    private func scanFolder() {
        pending = nil
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var fresh: [String: Entry] = [:]
        let decoder = JSONDecoder()
        for name in names where name.hasSuffix(".json") {
            let url = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let r = try? decoder.decode(Wire.Rendezvous.self, from: data) else { continue }
            guard isAlive(r.pid) else {
                try? FileManager.default.removeItem(at: url) // killed app, file left behind
                continue
            }
            fresh[name] = Entry(fileName: name, rendezvous: r)
        }
        let old = lock.withLock { () -> [String: Entry] in
            defer { known = fresh }
            return known
        }
        // New files before lost ones: an app relaunched in the same Simulator (new pid, same
        // deviceId) gets its new path before the old one goes, so the row reads Reconnecting
        // → Live instead of flashing Disconnected (F2 matrix #8, make-before-break).
        var events: [Event] = []
        for name in fresh.keys.sorted() {
            guard let entry = fresh[name] else { continue }
            if let before = old[name] {
                if before != entry { events.append(.updated(entry)) }
            } else {
                events.append(.found(entry))
            }
        }
        for name in old.keys.sorted() where fresh[name] == nil { events.append(.lost(fileName: name)) }
        if !fresh.isEmpty { graceCheck?.cancel() }
        events.forEach { onEvent?($0) }
    }

    // MARK: Fallback scan triggers

    /// Watches for Simulator.app launches (`NSWorkspace`, event-driven).
    func observeSimulatorLaunches() {
        queue.async { [weak self] in
            guard let self, self.launchObserver == nil else { return }
            self.launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == Self.simulatorBundleId { self?.simulatorDidLaunch() }
            }
        }
    }

    /// Simulator.app started: scan once if no rendezvous file appears within `launchGrace`.
    func simulatorDidLaunch() {
        queue.async { [weak self] in
            guard let self else { return }
            self.graceCheck?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.graceCheck = nil
                if self.lock.withLock({ self.known.isEmpty }) { self.runScan() }
            }
            self.graceCheck = work
            self.queue.asyncAfter(deadline: .now() + self.config.launchGrace, execute: work)
        }
    }

    /// The device picker opened: scan now.
    func pickerOpened() {
        queue.async { self.runScan() }
    }

    private func runScan() {
        guard !scanning else { rescanAfterScan = true; return }
        scanning = true
        let covered = Set(lock.withLock { known.values.map(\.rendezvous.port) })
        let ports = config.scanPorts.filter { !covered.contains($0) }
        Self.probe(ports: ports, timeout: config.probeTimeout, queue: queue) { [weak self] open in
            guard let self else { return }
            self.scanning = false
            // A file may have arrived while probing.
            let nowCovered = Set(self.lock.withLock { self.known.values.map(\.rendezvous.port) })
            self.onScanResult?(open.filter { !nowCovered.contains($0) })
            if self.rescanAfterScan { self.rescanAfterScan = false; self.runScan() }
        }
    }

    // MARK: Port probe

    /// Opens a TCP connection to each `127.0.0.1:<port>` at the same time; a port is open
    /// when its connection reaches `.ready` within `timeout`. `done` runs once on `queue`
    /// with the open ports in ascending order.
    static func probe(ports: [UInt16], timeout: TimeInterval, queue: DispatchQueue, done: @escaping ([UInt16]) -> Void) {
        guard !ports.isEmpty else { return queue.async { done([]) } }
        var open: [UInt16] = []
        var remaining = ports.count
        var finished = Set<UInt16>()
        var connections: [UInt16: NWConnection] = [:]

        func finish(_ port: UInt16, isOpen: Bool) {
            guard !finished.contains(port) else { return }
            finished.insert(port)
            if isOpen { open.append(port) }
            connections.removeValue(forKey: port)?.cancel()
            remaining -= 1
            if remaining == 0 { done(open.sorted()) }
        }

        queue.async {
            for port in ports {
                guard let nwPort = NWEndpoint.Port(rawValue: port) else { finish(port, isOpen: false); continue }
                let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
                connections[port] = conn
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(port, isOpen: true)
                    case .waiting, .failed: finish(port, isOpen: false)
                    default: break
                    }
                }
                conn.start(queue: queue)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                for port in ports { finish(port, isOpen: false) }
            }
        }
    }
}
