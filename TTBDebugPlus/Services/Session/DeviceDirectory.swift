//
//  DeviceDirectory.swift
//  DebugCore — 2-TECH_DESIGN.md §2, §5; PROTOCOL.md §7.2: one row per device, whatever the path
//
//  Paths (USB, Simulator, LAN, relay) come and go as `Candidate`s. The directory:
//
//  - Groups them by `deviceId` (EC-2). A USB path does not know its deviceId before the
//    handshake; an alias ("usb:<udid>") learnt on the first `helloAck` names it next time,
//    so the right pairing secret signs the first `hello`.
//  - Prefers the best path: USB > Simulator > LAN > Relay. A better path that appears is
//    dialled while the current one stays up, and the worse one is closed only once the better
//    one is live (make-before-break).
//  - Fails over: the device lost its last live path → the best idle path is dialled at once,
//    resuming from the last record delivered on any path; records are de-duplicated per
//    origin session, so a failover loses nothing and repeats nothing (AC-10).
//  - Stores the secret of an in-band pairing (§6.4) in the `PairingStore`.
//  - QR pairing (§6.3, AC-27): while the Mac shows a QR, unpaired LAN / relay paths sign their
//    `hello` with the QR's pending secret (`beginTrial`). The secret itself never leaves the
//    Mac; only the device that scanned can verify the HMAC, so a verified `helloAck` on such a
//    dial commits the secret (`.pairedByQR`). Before the scan the device answers `badHmac`;
//    `retryTrials` dials again.
//  - Mac sleep / wake: drops are blamed on `macAsleep`; wake re-dials at once (EC-8).
//  - Media (PROTOCOL §5, §9): screenshots run on a second, on-demand link to the same path
//    (`sendMedia`), so a JPEG never queues behind logs. It joins the device's session and closes
//    when the session changes or the device loses its last path.
//
//  Everything runs on `queue` (shared with every supervisor and link); events are delivered there.
//

import Foundation
import os

final class DeviceDirectory: @unchecked Sendable {
    struct Candidate {
        /// Stable per path: "usb:<usbmux id>", "sim:<rendezvous file>", "lan:<service>".
        var key: String
        var path: TransportPath
        /// Known before the handshake (Simulator rendezvous, LAN TXT), else nil.
        var deviceId: UUID?
        /// A path-specific name that maps to the deviceId once learnt (USB udid).
        var alias: String?
        var name: String
        var dial: DeviceLinkSupervisor.Dial
        /// The Simulator's UDID (from its rendezvous file), shown on the picker row (AC-5).
        var simUDID: String? = nil
    }

    struct Snapshot: Equatable, Sendable {
        var deviceId: UUID
        var name: String
        var helloAck: Wire.HelloAck?
        /// nil = first dial still in progress.
        var liveness: LivenessState?
        /// The path the live link runs on.
        var activePath: TransportPath?
        /// Every path the device is seen on, best first.
        var paths: [TransportPath]
        var paired: Bool
        /// Set while the device is seen on a Simulator path (AC-5).
        var simUDID: String? = nil
    }

    enum Event: Sendable {
        case deviceUpdated(Snapshot)
        /// A LAN / relay dial signed with the QR's pending secret got a verified `helloAck`:
        /// the secret is now stored for this device (AC-27).
        case pairedByQR(deviceId: UUID, name: String)
        case deviceRemoved(UUID)
        /// The device runs a session this Mac has not seen yet (first contact, app relaunched).
        case sessionStarted(deviceId: UUID, previous: UUID?, current: UUID, devicePrev: UUID?)
        /// A ring record, exactly once per (origin session, seq).
        case record(deviceId: UUID, DeviceLink.Record)
        case message(deviceId: UUID, WireMessage)
    }

    var onEvent: ((Event) -> Void)?

    let queue: DispatchQueue
    let store: PairingStore
    /// Tunables for every supervisor; `link` and `macId` are set per path.
    let template: DeviceLinkSupervisor.Config
    private let clock: () -> TimeInterval

    private final class Path {
        var candidate: Candidate
        var deviceId: UUID?
        var supervisor: DeviceLinkSupervisor?
        var connected = false
        var liveness: LivenessState?
        /// The pending QR secret the last `hello` on this path was signed with.
        var dialedTrial: Data?

        init(_ candidate: Candidate) { self.candidate = candidate }
    }

    private struct DeviceState {
        var id: UUID
        var name: String
        var helloAck: Wire.HelloAck?
        var sessionId: UUID?
        /// Highest seq delivered per origin session (de-duplication + resume seed).
        var delivered: [UUID: UInt64] = [:]
        /// Lost its last live path at.
        var failedAt: TimeInterval?
        var everConnected = false
        /// The USB cable went away and no other path is left.
        var unplugged = false
        /// Its Simulator rendezvous file went away (the app quit or was killed) and no other
        /// path is left: "App exited", not "No response" (F2 matrix #8).
        var appExited = false
    }

    /// The on-demand media link of one device (PROTOCOL §5).
    private final class MediaLink {
        let link: DeviceLink
        var release: (() -> Void)?
        let sessionId: UUID?
        var live = false
        var pending: [(WireType, Data, ((Bool) -> Void)?)] = []

        init(link: DeviceLink, release: (() -> Void)?, sessionId: UUID?) {
            self.link = link
            self.release = release
            self.sessionId = sessionId
        }
    }

    private var paths: [String: Path] = [:]
    private var media: [UUID: MediaLink] = [:]
    private var devices: [UUID: DeviceState] = [:]
    private var published: [UUID: Snapshot] = [:]
    private var asleep = false
    /// The QR on screen: its secret signs `hello` on unpaired remote paths.
    private var trialSecret: Data?

    init(store: PairingStore, macName: String, template: DeviceLinkSupervisor.Config? = nil,
         queue: DispatchQueue = DispatchQueue(label: "ttb.device-directory"),
         clock: @escaping () -> TimeInterval = DeviceLink.uptime) {
        self.store = store
        self.queue = queue
        self.clock = clock
        var t = template ?? DeviceLinkSupervisor.Config(macId: store.macId, macName: macName, link: .usb)
        t.macId = store.macId
        t.macName = macName
        self.template = t
    }

    // MARK: Paths

    /// A path appeared or changed (new port, new name).
    func upsert(_ candidate: Candidate) {
        queue.async { self.upsertOnQueue(candidate) }
    }

    /// The path is gone (usbmux detach, rendezvous lost, Bonjour removed).
    func remove(key: String) {
        queue.async { self.removeOnQueue(key: key) }
    }

    /// Unpair (§6.4): forget the secret and the row; its paths are closed.
    func forget(deviceId: UUID) {
        queue.async {
            self.store.removeSecret(for: deviceId)
            for (key, p) in self.paths where p.deviceId == deviceId {
                self.stopSupervisor(p)
                self.paths.removeValue(forKey: key)
            }
            self.closeMedia(deviceId)
            self.devices.removeValue(forKey: deviceId)
            self.published.removeValue(forKey: deviceId)
            self.onEvent?(.deviceRemoved(deviceId))
        }
    }

    // MARK: QR pairing (AC-27)

    /// A QR is on screen: unpaired LAN / relay paths sign with `secret` from now on.
    func beginTrial(_ secret: Data) {
        queue.async {
            self.trialSecret = secret
            self.retryTrialsOnQueue()
        }
    }

    /// The QR is gone (paired, cancelled, expired).
    func endTrial() {
        queue.async {
            self.trialSecret = nil
            self.paths.values.forEach { $0.dialedTrial = nil }
        }
    }

    /// Dials again every unpaired remote path whose last try ended (the device answers
    /// `badHmac` until it has scanned). No-op without a trial.
    func retryTrials() {
        queue.async { self.retryTrialsOnQueue() }
    }

    /// Dials the device again now (Retry on a Disconnected row).
    func redial(deviceId: UUID) {
        queue.async {
            for p in self.pathsOf(deviceId) {
                if let s = p.supervisor, !s.isFinished { s.redialNow() }
            }
            if !self.hasConnectedPath(deviceId), let p = self.pathsOf(deviceId).first(where: { $0.supervisor?.isFinished ?? true }) {
                self.startSupervisor(p)
            }
        }
    }

    func stopAll() {
        queue.async {
            self.paths.values.forEach(self.stopSupervisor)
            Array(self.media.keys).forEach(self.closeMedia)
        }
    }

    // MARK: Mac sleep / wake (EC-8)

    func noteSleep() {
        queue.async {
            self.asleep = true
            self.paths.values.forEach { $0.supervisor?.setFailureHint(.macAsleep) }
        }
    }

    func noteWake() {
        queue.async {
            self.asleep = false
            for p in self.paths.values {
                p.supervisor?.setFailureHint(nil)
                p.supervisor?.redialNow()
            }
            for id in Array(self.devices.keys) where !self.hasConnectedPath(id) { self.startStandby(of: id) }
        }
    }

    // MARK: Sending / reading

    /// Sends on the device's live path. Call from any queue; `completion` on `queue`.
    func send(_ type: WireType, body: Data, to deviceId: UUID, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            let ok = self.bestConnected(deviceId)?.supervisor?.send(type, body: body) ?? false
            completion?(ok)
        }
    }

    /// Sends on the device's media link (screenshots), dialled on demand on its live path.
    /// Messages sent while it handshakes go out once it is live. `completion` on `queue`.
    func sendMedia(_ type: WireType, body: Data, to deviceId: UUID, completion: ((Bool) -> Void)? = nil) {
        queue.async { self.sendMediaOnQueue(type, body: body, to: deviceId, completion: completion) }
    }

    /// Blocking read for tests and diagnostics. Never call on `queue`.
    func snapshot(of deviceId: UUID) -> Snapshot? {
        queue.sync { devices[deviceId].map(makeSnapshot) }
    }

    /// Signals (pong age, heartbeat age, RTT) of the device's live link, if any. Diagnostics.
    func linkSignals(of deviceId: UUID) -> DeviceLink.Signals? {
        queue.sync { bestConnected(deviceId)?.supervisor?.linkSignals }
    }

    /// The device's state, read on `queue` (from an `onEvent` handler).
    func snapshotOnQueue(of deviceId: UUID) -> Snapshot? {
        dispatchPrecondition(condition: .onQueue(queue))
        return devices[deviceId].map(makeSnapshot)
    }

    var snapshots: [Snapshot] {
        queue.sync { devices.values.map(makeSnapshot).sorted { $0.name < $1.name } }
    }

    // MARK: - On queue

    private func upsertOnQueue(_ c: Candidate) {
        if let p = paths[c.key] {
            p.candidate = c
            if p.deviceId == nil { p.deviceId = resolveDeviceId(c) }
            if let id = p.deviceId { ensureDevice(id, name: c.name) }
            if let s = p.supervisor, !s.isFinished {
                s.redialNow()
            } else if shouldStart(p) {
                startSupervisor(p)
            }
            if let id = p.deviceId { publish(id) }
            return
        }
        let p = Path(c)
        p.deviceId = resolveDeviceId(c)
        paths[c.key] = p
        if let id = p.deviceId {
            ensureDevice(id, name: c.name)
            devices[id]?.unplugged = false
            devices[id]?.appExited = false
        }
        if shouldStart(p) { startSupervisor(p) }
        if let id = p.deviceId { publish(id) }
    }

    private func removeOnQueue(key: String) {
        guard let p = paths.removeValue(forKey: key) else { return }
        let wasConnected = p.connected
        stopSupervisor(p)
        guard let id = p.deviceId, devices[id] != nil else { return }
        if !hasConnectedPath(id) { closeMedia(id) }
        let rest = pathsOf(id)
        if p.candidate.path == .usb, rest.isEmpty { devices[id]?.unplugged = true }
        if p.candidate.path == .simulator, rest.isEmpty { devices[id]?.appExited = true }
        if !hasConnectedPath(id) {
            if wasConnected, devices[id]?.failedAt == nil { devices[id]?.failedAt = clock() }
            startStandby(of: id)
        }
        publish(id)
    }

    private func resolveDeviceId(_ c: Candidate) -> UUID? {
        c.deviceId ?? c.alias.flatMap { store.deviceId(forAlias: $0) }
    }

    private func ensureDevice(_ id: UUID, name: String) {
        if devices[id] == nil { devices[id] = DeviceState(id: id, name: name) }
    }

    private func pathsOf(_ id: UUID) -> [Path] {
        paths.values.filter { $0.deviceId == id }.sorted { $0.candidate.path < $1.candidate.path }
    }

    private func hasConnectedPath(_ id: UUID) -> Bool { pathsOf(id).contains { $0.connected } }

    private func bestConnected(_ id: UUID) -> Path? { pathsOf(id).first { $0.connected } }

    /// Unknown device, nothing live, or a better path than the live one (make-before-break).
    private func shouldStart(_ p: Path) -> Bool {
        guard let id = p.deviceId, let best = bestConnected(id) else { return true }
        return p.candidate.path < best.candidate.path
    }

    /// Dials the best path of the device that has no running supervisor.
    private func startStandby(of id: UUID) {
        guard let p = pathsOf(id).first(where: { $0.supervisor?.isFinished ?? true }) else { return }
        startSupervisor(p)
    }

    private func retryTrialsOnQueue() {
        guard trialSecret != nil else { return }
        for p in paths.values where p.candidate.path.isRemote && (p.supervisor?.isFinished ?? true) {
            if let id = p.deviceId, store.isPaired(id) { continue }
            startSupervisor(p)
        }
    }

    /// Stored secret, else the QR's pending secret on an unpaired remote path.
    private func secret(for p: Path) -> Data? {
        if let id = p.deviceId, let s = store.secret(for: id) {
            p.dialedTrial = nil
            return s
        }
        p.dialedTrial = p.candidate.path.isRemote ? trialSecret : nil
        return p.dialedTrial
    }

    private func startSupervisor(_ p: Path) {
        stopSupervisor(p)
        var cfg = template
        cfg.link = Self.wireLink(p.candidate.path)
        if p.candidate.path == .usb {
            // A USB dial is a local usbmux request: re-dial at least every 2 s inside the window
            // (an 8 s step missed a relaunch by 4 s in the F1 soak) and keep dialling past it,
            // since a relaunched app raises no usbmux event.
            cfg.backoff = cfg.backoff.map { min($0, 2) }
            if cfg.keepDialingAfterWindow == nil { cfg.keepDialingAfterWindow = 3 }
        }
        let s = DeviceLinkSupervisor(
            config: cfg, queue: queue,
            pairingSecret: { [weak self, weak p] in
                guard let self, let p else { return nil }
                return self.secret(for: p)
            },
            dial: { [weak p] q, done in
                guard let p else { return done(nil) }
                p.candidate.dial(q, done)
            },
            resumeSeed: { [weak self, weak p] in
                guard let self, let id = p?.deviceId else { return [:] }
                return self.devices[id]?.delivered ?? [:]
            },
            clock: clock)
        s.onEvent = { [weak self, weak p] event in
            guard let self, let p else { return }
            self.handle(event, on: p)
        }
        if asleep { s.setFailureHint(.macAsleep) }
        p.supervisor = s
        s.start()
    }

    private static let log = Logger(subsystem: "com.ttbdebugplus", category: "DeviceDirectory")

    /// Review 2026-12-06 (HIGH): any local process can write a Simulator rendezvous file that
    /// claims a real device's `deviceId` and answer `needsPair`. In-band pairing may only
    /// replace an existing secret when nothing says the id belongs to a device on another path.
    private func inBandPairingAllowed(_ deviceId: UUID, on p: Path) -> Bool {
        if let announced = p.candidate.deviceId, announced != deviceId { return false }
        guard store.isPaired(deviceId), p.candidate.path != .usb else { return true }
        if store.aliases(of: deviceId).contains(where: { $0.hasPrefix("usb:") }) { return false }
        return !paths.values.contains { $0 !== p && $0.deviceId == deviceId && $0.candidate.path != p.candidate.path }
    }

    private func stopSupervisor(_ p: Path) {
        guard let s = p.supervisor else { return }
        s.onEvent = nil
        s.stop()
        p.supervisor = nil
        p.connected = false
        p.liveness = nil
    }

    // MARK: Supervisor events

    private func handle(_ event: DeviceLinkSupervisor.Event, on p: Path) {
        guard paths[p.candidate.key] === p else { return }
        switch event {
        case .connected(let ack):
            connected(ack, on: p)
        case .paired(let deviceId, let secret):
            guard inBandPairingAllowed(deviceId, on: p) else {
                Self.log.warning("Refused in-band pairing on \(p.candidate.key, privacy: .public): it would replace the secret of a device seen on another path")
                return stopSupervisor(p)
            }
            store.save(secret: secret, for: deviceId)
            p.deviceId = deviceId
            if let alias = p.candidate.alias { store.setAlias(alias, deviceId: deviceId) }
        case .record(let r):
            guard let id = p.deviceId, devices[id] != nil else { return }
            if let last = devices[id]?.delivered[r.sessionId], r.seq <= last { return }
            devices[id]?.delivered[r.sessionId] = r.seq
            onEvent?(.record(deviceId: id, r))
        case .message(let m):
            guard let id = p.deviceId else { return }
            onEvent?(.message(deviceId: id, m))
        case .liveness(let state):
            p.liveness = state
            if let id = p.deviceId { publish(id) }
        case .linkClosed:
            let was = p.connected
            p.connected = false
            guard let id = p.deviceId else { return }
            if !hasConnectedPath(id) { closeMedia(id) }
            if was, !hasConnectedPath(id) {
                if devices[id]?.failedAt == nil { devices[id]?.failedAt = clock() }
                startStandby(of: id)
            }
            publish(id)
        case .sessionStarted:
            break // reported per device in `connected`
        }
    }

    private func connected(_ ack: Wire.HelloAck, on p: Path) {
        let id = ack.deviceId
        if let old = p.deviceId, old != id, devices[old] != nil, pathsOf(old).count == 1 {
            // The path was filed under a stale id; the device says otherwise.
            devices.removeValue(forKey: old)
            published.removeValue(forKey: old)
            onEvent?(.deviceRemoved(old))
        }
        p.deviceId = id
        p.connected = true
        var pairedByQR = false
        if let trial = p.dialedTrial {
            p.dialedTrial = nil
            if store.secret(for: id) == nil {
                store.save(secret: trial, for: id)
                pairedByQR = true
            }
        }
        if let alias = p.candidate.alias { store.setAlias(alias, deviceId: id) }
        ensureDevice(id, name: ack.deviceName)
        devices[id]?.name = ack.deviceName
        devices[id]?.helloAck = ack
        devices[id]?.failedAt = nil
        devices[id]?.unplugged = false
        devices[id]?.appExited = false
        devices[id]?.everConnected = true
        if devices[id]?.sessionId != ack.sessionId {
            let previous = devices[id]?.sessionId
            devices[id]?.sessionId = ack.sessionId
            closeMedia(id)
            onEvent?(.sessionStarted(deviceId: id, previous: previous, current: ack.sessionId,
                                     devicePrev: ack.prevSessionId))
        }
        // Break: close every live or dialling path worse than the best live one.
        if let best = bestConnected(id) {
            for other in pathsOf(id) where other !== best && other.candidate.path > best.candidate.path {
                stopSupervisor(other)
            }
        }
        if pairedByQR { onEvent?(.pairedByQR(deviceId: id, name: ack.deviceName)) }
        publish(id)
    }

    // MARK: Media link (PROTOCOL §5)

    private func sendMediaOnQueue(_ type: WireType, body: Data, to id: UUID, completion: ((Bool) -> Void)?) {
        if let m = media[id] {
            if m.live { let ok = m.link.send(type, body: body); completion?(ok); return }
            m.pending.append((type, body, completion))
            return
        }
        guard let best = bestConnected(id) else { return completion?(false) ?? () }
        let sessionId = devices[id]?.sessionId
        let path = best.candidate.path
        best.candidate.dial(queue) { [weak self] dialed in
            guard let self else { dialed?.release?(); return }
            self.queue.async {
                self.mediaDialed(dialed, id: id, path: path, sessionId: sessionId, first: (type, body, completion))
            }
        }
    }

    private func mediaDialed(_ dialed: DeviceLinkSupervisor.Dialed?, id: UUID, path: TransportPath, sessionId: UUID?,
                             first: (WireType, Data, ((Bool) -> Void)?)) {
        // Another request may have opened it while this one dialled; the session may have moved on.
        if let m = media[id] {
            dialed?.transport.cancel()
            dialed?.release?()
            if m.live { let ok = m.link.send(first.0, body: first.1); first.2?(ok) } else { m.pending.append(first) }
            return
        }
        guard let dialed, hasConnectedPath(id), devices[id]?.sessionId == sessionId else {
            dialed?.transport.cancel()
            dialed?.release?()
            first.2?(false)
            return
        }
        let cfg = DeviceLink.Config(link: Self.wireLink(path), channel: .media, macId: template.macId,
                                    macName: template.macName, pairingSecret: store.secret(for: id),
                                    sessionId: sessionId, handshakeTimeout: template.handshakeTimeout,
                                    allowInBandPairing: false)
        let link = DeviceLink(transport: dialed.transport, config: cfg, clock: clock)
        let m = MediaLink(link: link, release: dialed.release, sessionId: sessionId)
        m.pending = [first]
        media[id] = m
        link.onEvent = { [weak self, weak m] event in
                guard let self, let m, self.media[id] === m else { return }
            switch event {
            case .connected:
                m.live = true
                let queued = m.pending
                m.pending = []
                // Send first: `done?(send(...))` would skip the send when there is no completion.
                for (type, body, done) in queued { let ok = m.link.send(type, body: body); done?(ok) }
            case .message(let msg):
                self.onEvent?(.message(deviceId: id, msg))
            case .closed:
                m.link.onEvent = nil
                self.dropMedia(id)
            default:
                break
            }
        }
        link.start()
    }

    /// Closes the device's media link; queued sends fail.
    private func closeMedia(_ id: UUID) {
        guard let m = media[id] else { return }
        m.link.onEvent = nil
        m.link.cancel()
        dropMedia(id, m)
    }

    private func dropMedia(_ id: UUID, _ given: MediaLink? = nil) {
        guard let m = given ?? media[id] else { return }
        if media[id] === m { media.removeValue(forKey: id) }
        m.release?()
        m.release = nil
        let queued = m.pending
        m.pending = []
        queued.forEach { $0.2?(false) }
    }

    /// Test hook: whether the device has a media link (live or handshaking). Never call on `queue`.
    func hasMediaLink(_ deviceId: UUID) -> Bool { queue.sync { media[deviceId] != nil } }

    // MARK: Snapshot

    private func publish(_ id: UUID) {
        guard let d = devices[id] else { return }
        let snap = makeSnapshot(d)
        guard published[id] != snap else { return }
        published[id] = snap
        onEvent?(.deviceUpdated(snap))
    }

    private func makeSnapshot(_ d: DeviceState) -> Snapshot {
        let ps = pathsOf(d.id)
        let best = ps.first { $0.connected }
        return Snapshot(deviceId: d.id, name: d.name, helloAck: d.helloAck, liveness: liveness(d, ps, best),
                        activePath: best?.candidate.path, paths: ps.map(\.candidate.path),
                        paired: store.isPaired(d.id),
                        simUDID: ps.lazy.compactMap(\.candidate.simUDID).first)
    }

    private func liveness(_ d: DeviceState, _ ps: [Path], _ best: Path?) -> LivenessState? {
        if let best { return best.liveness ?? .live(link: Self.wireLink(best.candidate.path)) }
        if let bg = ps.compactMap(\.liveness).first(where: { $0.kind == .background }) { return bg }
        let running = ps.filter { $0.supervisor.map { !$0.isFinished } ?? false }
        if running.isEmpty {
            if d.unplugged { return .disconnected(.cableUnplugged) }
            if d.appExited { return .disconnected(.appExited) }
            for p in ps {
                if case .disconnected(let reason)? = p.liveness { return .disconnected(reason) }
            }
            return d.everConnected ? .disconnected(asleep ? .macAsleep : .noResponse) : nil
        }
        // A path that keeps dialling past its window (USB, `keepDialingAfterWindow`) is still
        // running but has already given up: when every running path says so, so does the row
        // (F1 soak: the row stayed "Reconnecting" for good after a kill).
        let given = running.compactMap { p -> DisconnectReason? in
            if case .disconnected(let reason)? = p.liveness { return reason }
            return nil
        }
        if let reason = given.first, given.count == running.count { return .disconnected(reason) }
        if let failedAt = d.failedAt {
            // One window for the row, counted from the row's first failure: each path counts
            // its own window after its own dial, which kept the row "Reconnecting" for 31-37 s
            // (review LOW #6).
            let elapsed = max(0, clock() - failedAt)
            if elapsed > LivenessEvaluator.reconnectWindow { return .disconnected(given.first ?? .noResponse) }
            return .reconnecting(for: elapsed)
        }
        for p in running {
            if let s = p.liveness, s.kind != .live { return s }
        }
        return nil
    }

    static func wireLink(_ path: TransportPath) -> WireLink {
        switch path {
        case .usb: return .usb
        case .simulator: return .simulator
        case .lan: return .lan
        case .relay: return .relay
        }
    }
}

extension DeviceDirectory.Candidate {
    /// The same candidate tagged with its Simulator UDID (AC-5).
    func withSimUDID(_ udid: String) -> Self {
        var c = self
        c.simUDID = udid.isEmpty ? nil : udid
        return c
    }
}
