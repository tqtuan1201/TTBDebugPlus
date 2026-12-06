//
//  SessionController.swift
//  DebugCore — 2-TECH_DESIGN.md §2, §5: the Mac's discovery → DeviceDirectory → UI wiring
//
//  Owns the pairing store and the `DeviceDirectory`, and feeds it the paths it sees:
//
//  - USB (usbmuxd): "usb:<id>", alias "usb:<udid>"; dial = usbmux Connect on the first app
//    port that answers → `UsbBridge` → `WSLink` over loopback. Detach → path removed.
//  - Simulator (rendezvous files): "sim:<file>", deviceId known, loopback port.
//  - LAN (Bonjour): "lan:<deviceId>" for every advert. An unpaired one answers
//    `bye{pairRequired}` and its row offers "Pair with QR…" (AC-8).
//  - Relay (`relayURL`, §8): "relay:<deviceId>" for every paired device; the WSLink sends
//    `relayHello{mac, room}` first, then the normal signed handshake runs end to end.
//  - QR pairing (AC-27, §6.3): `startPairing` makes the secret the QR carries; the directory
//    signs unpaired LAN / relay dials with it and retries every 2 s until the phone that
//    scanned answers. The secret never goes on the wire.
//
//  Starts all three at once with no user action (AC-2). Publishes `devices` on the main
//  actor at most 10 times a second; records go to `onRecord` on the directory queue (C6).
//  Mac sleep / wake → `noteSleep` / `noteWake` + rendezvous rescan (EC-8).
//

import AppKit
import Combine
import Foundation
import Network

@MainActor
final class SessionController: ObservableObject {
    /// One row per device, sorted by name.
    @Published private(set) var devices: [DeviceDirectory.Snapshot] = []
    /// USB devices that refused the dial for lack of a pair record: locked, or Trust not
    /// tapped yet (EC-1). Keyed by `usbKey`; cleared on a good dial, Trust or unplug.
    @Published private(set) var untrustedUSB: Set<String> = []
    /// The QR on screen and how far it got; nil when no pairing sheet is open.
    @Published private(set) var pairing: PairingSession?

    /// Every ring record, exactly once, on `directory.queue` (LogStore hooks in here).
    nonisolated(unsafe) var onRecord: ((UUID, DeviceLink.Record) -> Void)?
    /// Other device messages (snapshots, replies…), on `directory.queue`.
    nonisolated(unsafe) var onMessage: ((UUID, WireMessage) -> Void)?
    /// A device session began (new or resumed): its helloAck and the path it came up on,
    /// on `directory.queue`, before that session's first record (LogStore opens it here).
    nonisolated(unsafe) var onSessionStarted: ((UUID, Wire.HelloAck, TransportPath?) -> Void)?

    static let appPorts: ClosedRange<UInt16> = 47810 ... 47825

    let store: PairingStore
    let directory: DeviceDirectory
    private let usbmux: UsbmuxClient
    private let rendezvous: SimulatorRendezvous
    private let lan: LanBrowser
    private let throttle: PublishThrottle<UUID, DeviceDirectory.Snapshot>
    private var sleepObservers: [NSObjectProtocol] = []
    private var running = false
    private var pairedIds: Set<UUID> = []
    private var relayKeys: Set<String> = []
    private let macName: String
    private var pairingTimer: Timer?
    /// Unpaired LAN adverts (id → name), mirrored from the browser queue.
    private var unpairedLan: [UUID: String] = [:]
    /// Unpaired adverts already there when the QR went up: not a sign of a scan.
    private var pairingBaseline: Set<UUID> = []

    static let pairingRelayKey = "relay:pairing"
    /// How often unpaired remote paths are dialled again while the QR is up.
    static let pairingRetryInterval: TimeInterval = 2

    /// The relay this Mac dials paired devices through (`ws` / `wss`); nil = no relay path.
    /// Set it after `start()`; a non-ws URL is ignored.
    var relayURL: URL? {
        didSet {
            if let url = relayURL, !RelayHub.isRelayURL(url) { relayURL = nil } // no re-entry inside didSet
            if relayURL != oldValue { refreshRelay(redialAll: true) }
        }
    }

    init(store: PairingStore? = nil, macName: String = Host.current().localizedName ?? "Mac",
         usbmux: UsbmuxClient = UsbmuxClient(callbackQueue: .main),
         rendezvousFolder: URL = SimulatorRendezvous.defaultFolder,
         bonjourDomain: String? = nil) {
        let store = store ?? Self.defaultStore()
        self.store = store
        self.macName = macName
        let directory = DeviceDirectory(store: store, macName: macName)
        self.directory = directory
        self.usbmux = usbmux
        rendezvous = SimulatorRendezvous(folder: rendezvousFolder)
        lan = LanBrowser(isPaired: { store.isPaired($0) }, domain: bonjourDomain)
        throttle = PublishThrottle(interval: 0.1)
        pairedIds = store.pairedDeviceIds

        throttle.onFlush = { [weak self] rows in
            MainActor.assumeIsolated { self?.devices = rows.sorted { ($0.name, $0.deviceId.uuidString) < ($1.name, $1.deviceId.uuidString) } }
        }
        directory.onEvent = { [weak self] e in self?.handle(e) }
        usbmux.onEvent = { [weak self] e in MainActor.assumeIsolated { self?.usbEvent(e) } }
        rendezvous.onEvent = { [weak self] e in self?.simEvent(e) }
        lan.onChange = { [weak self] services in self?.lanChanged(services) }
    }

    /// Keychain, or an in-memory store for this run when the Keychain cannot be read.
    /// Debug builds are signed ad hoc, so every rebuild is a new code identity and the login
    /// keychain would ask "DebugKit wants to use …" on each launch, blocking the window.
    /// They keep pairing in a 0600 file instead (`FilePairingStore`); Release keeps the Keychain.
    static func defaultStore() -> PairingStore {
        #if DEBUG
        if let store = try? FilePairingStore() { return store }
        return InMemoryPairingStore()
        #else
        return (try? KeychainPairingStore()) ?? InMemoryPairingStore()
        #endif
    }

    // MARK: Lifecycle

    func start() {
        guard !running else { return }
        running = true
        usbmux.start()
        rendezvous.start()
        rendezvous.observeSimulatorLaunches()
        lan.start()
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.directory.noteSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.directory.noteWake()
                    self?.rendezvous.rescan()
                }
            },
        ]
    }

    func stop() {
        guard running else { return }
        running = false
        sleepObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        sleepObservers = []
        usbmux.stop()
        rendezvous.stop()
        lan.stop()
        relayKeys = []
        untrustedUSB = []
        cancelPairing()
        directory.stopAll()
    }

    /// The device picker opened: probe the Simulator port range now.
    func pickerOpened() { rendezvous.pickerOpened() }

    /// Unpair (§6.4).
    func forget(_ deviceId: UUID) {
        directory.forget(deviceId: deviceId)
        lan.refreshPairing()
        refreshRelay()
    }

    func send(_ type: WireType, body: Data, to deviceId: UUID, completion: ((Bool) -> Void)? = nil) {
        directory.send(type, body: body, to: deviceId, completion: completion)
    }

    /// Sends on the device's media link (screenshot requests), opened on demand.
    func sendMedia(_ type: WireType, body: Data, to deviceId: UUID, completion: ((Bool) -> Void)? = nil) {
        directory.sendMedia(type, body: body, to: deviceId, completion: completion)
    }

    /// Retry on a Disconnected device: dial its paths again now.
    func retry(_ deviceId: UUID) {
        directory.redial(deviceId: deviceId)
    }

    // MARK: QR pairing (main) — AC-8, AC-27

    /// Puts a fresh QR up (or replaces the one showing).
    func startPairing(now: Date = Date()) {
        endPairingPaths()
        let session = PairingSession.start(macId: store.macId, macName: macName, relay: relayURL, now: now)
        pairing = session
        pairingBaseline = Set(unpairedLan.keys)
        directory.beginTrial(session.uri.secret)
        if let url = relayURL,
           let c = Self.relayCandidate(url: url, key: Self.pairingRelayKey, deviceId: nil,
                                       secret: session.uri.secret, name: "iPhone (Relay)") {
            directory.upsert(c)
        }
        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: Self.pairingRetryInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pairingTick() }
        }
    }

    /// "Refresh code" / "Try again": a new secret, a new QR.
    func refreshPairing(now: Date = Date()) { startPairing(now: now) }

    /// The sheet closed (Cancel, Esc, or after success).
    func cancelPairing() {
        endPairingPaths()
        pairing = nil
    }

    /// Timer body: expire the QR, else dial unpaired remote paths again.
    func pairingTick(now: Date = Date()) {
        guard let session = pairing, session.isOpen else { return }
        if session.remaining(now: now) <= 0 {
            endPairingPaths()
            pairing?.phase = .expired
            return
        }
        directory.retryTrials()
    }

    private func endPairingPaths() {
        pairingTimer?.invalidate()
        pairingTimer = nil
        guard pairing != nil else { return }
        directory.endTrial()
        if relayURL != nil { directory.remove(key: Self.pairingRelayKey) }
    }

    private func pairedByQR(_ id: UUID, name: String) {
        guard pairing?.isOpen == true else { return }
        notePaired(id)       // adds "relay:<id>" before the pairing path goes
        endPairingPaths()
        pairing?.phase = .paired(deviceId: id, name: name)
    }

    private func lanUnpairedChanged(_ unpaired: [UUID: String]) {
        let fresh = unpaired.filter { !unpairedLan.keys.contains($0.key) && !pairingBaseline.contains($0.key) }
        unpairedLan = unpaired
        guard let session = pairing, session.phase == .waiting, let first = fresh.first else { return }
        pairing?.phase = .handshaking(name: first.value)
    }

    private func pairingDialFailed(_ message: String) {
        guard let session = pairing, session.isOpen else { return }
        if case .failed = session.phase { return }
        pairing?.phase = .failed(message: message)
    }

    // MARK: Directory events (directory queue)

    nonisolated private func handle(_ e: DeviceDirectory.Event) {
        switch e {
        case .deviceUpdated(let s):
            throttle.update(s.deviceId, s)
            // A killed Simulator app leaves its rendezvous file behind; re-read the folder so
            // the row says "App exited" instead of reconnecting for the whole window (F2 #8).
            if case .reconnecting? = s.liveness, s.paths.contains(.simulator) { rendezvous.linkDropped() }
            if s.paired { Task { @MainActor [weak self] in self?.notePaired(s.deviceId) } }
            if !s.paired, case .disconnected(let reason)? = s.liveness,
               let message = PairingSession.failureMessage(reason) {
                Task { @MainActor [weak self] in self?.pairingDialFailed(message) }
            }
        case .pairedByQR(let id, let name):
            Task { @MainActor [weak self] in self?.pairedByQR(id, name: name) }
        case .deviceRemoved(let id):
            throttle.remove(id)
        case .record(let id, let r):
            onRecord?(id, r)
        case .message(let id, let m):
            onMessage?(id, m)
        case .sessionStarted(let id, _, _, _):
            if let s = directory.snapshotOnQueue(of: id), let ack = s.helloAck {
                onSessionStarted?(id, ack, s.activePath)
            }
        }
    }

    /// A device got paired in-band over USB / Simulator: its LAN advert is now usable.
    private func notePaired(_ id: UUID) {
        guard pairedIds.insert(id).inserted else { return }
        lan.refreshPairing()
        refreshRelay()
    }

    // MARK: Relay (main)

    /// One relay path per paired device; re-run when the URL or the paired set changes.
    /// A new URL re-dials every path; a newly paired device only adds its own.
    private func refreshRelay(redialAll: Bool = false) {
        let next = relayURL.map { url in
            store.pairedDeviceIds.compactMap { id in
                store.secret(for: id).flatMap { Self.relayCandidate(url: url, deviceId: id, secret: $0) }
            }
        } ?? []
        let keys = Set(next.map(\.key))
        for gone in relayKeys.subtracting(keys) { directory.remove(key: gone) }
        let known = redialAll ? [] : relayKeys
        relayKeys = keys
        next.filter { !known.contains($0.key) }.forEach(directory.upsert)
    }

    nonisolated static func relayKey(_ deviceId: UUID) -> String { "relay:\(deviceId.uuidString)" }

    /// PROTOCOL §8: room = `relayRoom(secret)`; nil when the URL is not `ws` / `wss`.
    nonisolated static func relayCandidate(url: URL, deviceId: UUID, secret: Data, name: String = "iPhone (Relay)",
                                           wsConfig: WSLink.Config = WSLink.Config()) -> DeviceDirectory.Candidate? {
        relayCandidate(url: url, key: relayKey(deviceId), deviceId: deviceId, secret: secret, name: name, wsConfig: wsConfig)
    }

    /// `deviceId` nil = the QR's pending room: whoever answers there and verifies is the phone
    /// that scanned (§6.3).
    nonisolated static func relayCandidate(url: URL, key: String, deviceId: UUID?, secret: Data, name: String,
                                           wsConfig: WSLink.Config = WSLink.Config()) -> DeviceDirectory.Candidate? {
        guard RelayHub.isRelayURL(url),
              let hello = try? RelayHub.helloFrame(role: .mac, room: SessionCrypto.relayRoom(pairingSecret: secret))
        else { return nil }
        return .init(key: key, path: .relay, deviceId: deviceId, alias: nil, name: name) { q, done in
            done(.init(transport: WSLink(endpoint: .url(url), config: wsConfig, queue: q, preamble: [hello])))
        }
    }

    // MARK: USB (main)

    private func usbEvent(_ e: UsbmuxClient.Event) {
        switch e {
        case .attached(let d), .paired(let d):
            guard d.isUSB else { return } // Wi-Fi sync devices come in over Bonjour instead
            if case .paired = e { untrustedUSB.remove(Self.usbKey(d)) }
            let key = Self.usbKey(d)
            directory.upsert(Self.usbCandidate(d, usbmux: usbmux, onTrust: { [weak self] trusted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.setTrusted(trusted, key: key) }
                }
            }))
        case .detached(let d):
            untrustedUSB.remove(Self.usbKey(d))
            directory.remove(key: Self.usbKey(d))
        }
    }

    private func setTrusted(_ trusted: Bool, key: String) {
        if trusted { untrustedUSB.remove(key) } else { untrustedUSB.insert(key) }
    }

    nonisolated static func usbKey(_ d: Usbmux.Device) -> String { "usb:\(d.id)" }

    /// - Parameter onTrust: true after a good dial, false when usbmux says the device is
    ///   untrusted (EC-1); called on any queue.
    nonisolated static func usbCandidate(_ d: Usbmux.Device, usbmux: UsbmuxClient,
                             wsConfig: WSLink.Config = WSLink.Config(),
                             onTrust: (@Sendable (Bool) -> Void)? = nil) -> DeviceDirectory.Candidate {
        .init(key: usbKey(d), path: .usb, deviceId: nil, alias: "usb:\(d.udid)", name: "iPhone (USB)") { q, done in
            Task {
                do {
                    let (_, pipe) = try await usbmux.connectFirst(d, ports: appPorts)
                    onTrust?(true)
                    let bridge = UsbBridge(pipe: pipe)
                    let port = try await bridge.start()
                    done(.init(transport: WSLink(loopbackPort: port, config: wsConfig, queue: q), release: { bridge.close() }))
                } catch {
                    if (error as? UsbmuxClient.ConnectError) == .untrusted { onTrust?(false) }
                    done(nil)
                }
            }
        }
    }

    // MARK: Simulator (rendezvous queue)

    nonisolated private func simEvent(_ e: SimulatorRendezvous.Event) {
        switch e {
        case .found(let entry), .updated(let entry):
            directory.upsert(Self.simCandidate(entry))
        case .lost(let fileName):
            directory.remove(key: Self.simKey(fileName))
        }
    }

    nonisolated static func simKey(_ fileName: String) -> String { "sim:\(fileName)" }

    nonisolated static func simCandidate(_ entry: SimulatorRendezvous.Entry,
                                         wsConfig: WSLink.Config = WSLink.Config()) -> DeviceDirectory.Candidate {
        let r = entry.rendezvous
        return .init(key: simKey(entry.fileName), path: .simulator, deviceId: r.deviceId, alias: nil, name: r.simName) { q, done in
            done(.init(transport: WSLink(loopbackPort: r.port, config: wsConfig, queue: q)))
        }.withSimUDID(r.simUDID)
    }

    // MARK: LAN (browser queue)

    nonisolated(unsafe) private var lanKeys: Set<String> = []

    nonisolated private func lanChanged(_ services: [LanBrowser.Service]) {
        let next = Self.lanCandidates(services)
        let keys = Set(next.map(\.key))
        for gone in lanKeys.subtracting(keys) { directory.remove(key: gone) }
        lanKeys = keys
        next.forEach(directory.upsert)
        var unpaired: [UUID: String] = [:]
        for s in services where !s.paired { unpaired[s.deviceId] = s.name }
        Task { @MainActor [weak self] in self?.lanUnpairedChanged(unpaired) }
    }

    nonisolated static func lanKey(_ deviceId: UUID) -> String { "lan:\(deviceId.uuidString)" }

    /// Every advert. An unpaired device is dialled unsigned and answers `bye{pairRequired}`,
    /// which turns its row into "Pair with QR…" (AC-8); during a QR pairing it is dialled
    /// signed with the pending secret instead.
    nonisolated static func lanCandidates(_ services: [LanBrowser.Service],
                                          wsConfig: WSLink.Config = WSLink.Config()) -> [DeviceDirectory.Candidate] {
        services.map { s in
            .init(key: lanKey(s.deviceId), path: .lan, deviceId: s.deviceId, alias: nil, name: s.name) { q, done in
                done(.init(transport: WSLink(endpoint: s.endpoint, config: wsConfig, queue: q)))
            }
        }
    }
}

// MARK: - Publish throttle

/// Coalesces keyed updates and flushes the full set at most once per `interval`, on the main
/// queue. Thread-safe.
final class PublishThrottle<Key: Hashable, Value>: @unchecked Sendable {
    var onFlush: (([Value]) -> Void)?
    private let interval: TimeInterval
    private let target: DispatchQueue
    private let lock = NSLock()
    private var values: [Key: Value] = [:]
    private var scheduled = false
    private var lastFlush: UInt64 = 0

    init(interval: TimeInterval, target: DispatchQueue = .main) {
        self.interval = interval
        self.target = target
    }

    func update(_ key: Key, _ value: Value) { mutate { $0[key] = value } }
    func remove(_ key: Key) { mutate { $0.removeValue(forKey: key) } }

    private func mutate(_ change: (inout [Key: Value]) -> Void) {
        let delay: TimeInterval? = lock.withLock {
            change(&values)
            guard !scheduled else { return nil }
            scheduled = true
            let since = TimeInterval(DispatchTime.now().uptimeNanoseconds &- lastFlush) / 1e9
            return max(0, interval - since)
        }
        guard let delay else { return }
        target.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flush() }
    }

    private func flush() {
        let snapshot = lock.withLock { () -> [Value] in
            scheduled = false
            lastFlush = DispatchTime.now().uptimeNanoseconds
            return Array(values.values)
        }
        onFlush?(snapshot)
    }
}
