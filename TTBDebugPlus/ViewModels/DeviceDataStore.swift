//
//  DeviceDataStore.swift
//  TTBDebugPlus — D3: the data the Console / Network / Device / Performance views read.
//
//  Replaces the old ConnectionManager (Bonjour server, JSON protocol). There is no server to
//  start: `start()` runs at launch and `SessionController` finds USB, Simulator, LAN and relay
//  devices by itself (AC-2). Every record is written to `LogStore` first; the views get the same
//  records as `DisplayRecord`s, batched to the main actor at most 5 times a second, and only
//  while records arrive (no timer when idle). HAR and `.ttbsession` export read LogStore (AC-21).
//

import Combine
import Foundation
import Observation

@Observable
@MainActor
final class DeviceDataStore {
    // MARK: State the views read

    private(set) var sessions: [String: DeviceSession] = [:]
    private(set) var totalAPILogs = 0
    private(set) var totalConsoleLogs = 0
    private(set) var totalPerformanceMetrics = 0
    /// Moves whenever devices or records change; views that print ages read it.
    private(set) var uiNow = Date()
    /// LogStore cannot write (disk full / read-only): views keep the live window only.
    private(set) var storeWarning: String?

    /// Newest device first, like before.
    var connectedDevices: [DeviceSession] {
        sessions.values.sorted { ($0.firstSeen, $0.id) > ($1.firstSeen, $1.id) }
    }

    var onlineDevices: [DeviceSession] { connectedDevices.filter(\.isOnline) }

    /// The device the views show. A live device is picked in the device picker; an opened
    /// archive is picked here. Nothing picked → the newest device.
    var selectedDeviceId: String? {
        get { importedSelection ?? connection.selectedDeviceId?.uuidString }
        set {
            if let newValue, sessions[newValue]?.isImported == true {
                importedSelection = newValue
            } else {
                importedSelection = nil
                connection.selectedDeviceId = newValue.flatMap(UUID.init(uuidString:))
            }
        }
    }

    var selectedDevice: DeviceSession? {
        if let id = selectedDeviceId { return sessions[id] }
        return connectedDevices.first
    }

    /// Selected device's API logs, or every device's (newest first) when none is selected.
    var allAPILogs: [APIRecord] {
        if let device = selectedDevice { return device.apiLogs }
        return connectedDevices.flatMap(\.apiLogs).sorted { $0.timestamp > $1.timestamp }
    }

    var allConsoleLogs: [ConsoleLine] {
        if let device = selectedDevice { return device.consoleLogs }
        return connectedDevices.flatMap(\.consoleLogs).sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: Wiring

    @ObservationIgnored let connection: ConnectionViewModel
    @ObservationIgnored let logStore: LogStore
    @ObservationIgnored private var importedSelection: String? {
        didSet { if importedSelection != oldValue { uiNow = Date() } }
    }
    @ObservationIgnored private let inbox = RecordInbox()
    @ObservationIgnored private var archives: [String: LogStore] = [:]
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private var started = false

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    static let apiCap = 5_000, apiDrop = 1_000
    static let consoleCap = 10_000, consoleDrop = 2_000

    init(connection: ConnectionViewModel, logStore: LogStore = LogStore()) {
        self.connection = connection
        self.logStore = logStore
        let controller = connection.controller
        let store = logStore, inbox = self.inbox

        // Directory queue → LogStore (its own queue) and the inbox; the main actor drains it.
        controller.onSessionStarted = { [weak self] deviceId, ack, path in
            store.beginSession(helloAck: ack, path: path)
            Task { @MainActor [weak self] in self?.sessionStarted(deviceId, ack, path) }
        }
        controller.onRecord = { [weak self] deviceId, record in
            guard inbox.isNew(record) else { return }
            store.append(record, deviceId: deviceId)
            guard let display = DisplayRecord(record) else { return }
            if inbox.push(deviceId, display) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    MainActor.assumeIsolated { self?.drain() }
                }
            }
        }
        controller.onMessage = { [weak self] deviceId, message in
            let now = Date()
            Task { @MainActor [weak self] in self?.handle(message, from: deviceId, at: now) }
        }
        logStore.onHealthChange = { [weak self] health in
            Task { @MainActor [weak self] in
                if case .failing(let why) = health {
                    self?.storeWarning = "Logs are not being saved to disk (\(why)). Live view still works."
                } else {
                    self?.storeWarning = nil
                }
            }
        }
        controller.$devices
            .sink { [weak self] in self?.apply($0) }
            .store(in: &cancellables)

        controller.relayURL = ConnectionSettings.load().relayURL.flatMap(URL.init(string:))
    }

    /// For SwiftUI previews: a throwaway store, nothing started.
    convenience init() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TTBDebugPlus-preview-\(UUID().uuidString)/store.sqlite")
        self.init(connection: ConnectionViewModel(controller: SessionController()),
                  logStore: LogStore(config: LogStore.Config(url: url)))
    }

    // MARK: Lifecycle

    /// At launch (AC-2): USB, Simulator, LAN and the relay start looking for devices.
    func start() {
        guard !started else { return }
        started = true
        connection.start()
        let settings = ConnectionSettings.load()
        relayHostPort = settings.relayHostPort ?? Int(RelayHub.defaultPort)
        if settings.hostRelay == true { startRelayHub(port: relayHostPort) }
    }

    /// App quit: close the live sessions in LogStore and write what is pending.
    func shutdown() {
        connection.stop()
        stopRelayHub()
        let now = LogStore.ms(Date())
        for s in sessions.values where !s.isImported {
            if let sid = s.currentSessionId { logStore.endSession(sid, at: now) }
        }
        logStore.flush()
        for a in archives.values { a.close() }
        archives.removeAll()
    }

    /// Picker "Retry" for the device the views show.
    func retrySelected() {
        guard let d = selectedDevice, !d.isImported else { return }
        connection.retry(d.uuid)
    }

    // MARK: Relay setting (Settings → Connection)

    var relayURLString: String {
        get { connection.controller.relayURL?.absoluteString ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = URL(string: trimmed).flatMap { RelayHub.isRelayURL($0) ? $0 : nil }
            connection.controller.relayURL = url
            var settings = ConnectionSettings.load()
            settings.relayURL = url?.absoluteString
            settings.save()
            uiNow = Date()
        }
    }

    // MARK: Relay host (Settings → Relay, TECH_DESIGN §2.5)

    /// This Mac runs the relay (`RelayHub`) for devices on other networks. The hub only
    /// forwards bytes; each session is still signed end to end with the pairing secret.
    private(set) var hostingRelay = false
    private(set) var relayHostPort = Int(RelayHub.defaultPort)
    private(set) var relayHostStatus: RelayHub.Status?
    private(set) var relayHostError: String?
    @ObservationIgnored private var relayHub: RelayHub?

    /// Turns the hub on or off and saves the choice (restored at the next launch).
    func setHostingRelay(_ on: Bool, port: Int) {
        var settings = ConnectionSettings.load()
        settings.hostRelay = on
        settings.relayHostPort = port
        settings.save()
        relayHostPort = port
        stopRelayHub()
        if on { startRelayHub(port: port) }
    }

    /// The address to give devices when they should use this Mac's hub. `.local` names work
    /// on the same network; for devices elsewhere the team puts the hub behind a public name.
    var suggestedRelayURL: String {
        let host = ProcessInfo.processInfo.hostName
        return "ws://\(host.isEmpty ? "localhost" : host):\(relayHostPort)"
    }

    private func startRelayHub(port: Int) {
        let hub = RelayHub()
        relayHub = hub
        hostingRelay = true
        relayHostError = nil
        hub.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.relayHub === hub else { return }
                self.relayHostStatus = status
            }
        }
        // `start` waits for the listener (up to 3 s): off the main thread.
        Task.detached { [weak self] in
            let result = Result(catching: { try hub.start(port: UInt16(clamping: port)) })
            await MainActor.run { [weak self] in
                guard let self, self.relayHub === hub else { return }
                switch result {
                case .success: self.relayHostStatus = hub.status
                case .failure(let error):
                    self.relayHostError = "Could not listen on port \(port): \(error)"
                    self.relayHub = nil
                    self.hostingRelay = false
                }
            }
        }
    }

    private func stopRelayHub() {
        relayHub?.stop()
        relayHub = nil
        hostingRelay = false
        relayHostStatus = nil
    }

    // MARK: Commands (AC-23)

    /// Sends `setAppearance {style}` to the selected device. Signed like every Wire message;
    /// the device's `commandResult` lands in `lastCommandResult`.
    @discardableResult
    func setAppearance(_ style: String, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let d = selectedDevice, !d.isImported, d.isOnline else { return false }
        let command = Wire.Command(args: .object(["style": .string(style)]), id: UUID(), name: "setAppearance")
        guard let body = try? Wire.encode(command) else { return false }
        connection.controller.send(.command, body: body, to: d.uuid, completion: completion)
        return true
    }

    /// Asks the selected device for a screenshot; it arrives as `latestScreenshot`.
    /// `scale` is a fraction of the screen's pixel size (0.1…1).
    @discardableResult
    func requestScreenshot(quality: Double = 0.7, scale: Double = 1) -> Bool {
        guard let d = selectedDevice, !d.isImported, d.isOnline else { return false }
        let request = Wire.ScreenshotRequest(id: UUID(), quality: quality, scale: scale)
        guard let body = try? Wire.encode(request) else { return false }
        connection.controller.sendMedia(.screenshotRequest, body: body, to: d.uuid)
        return true
    }

    // MARK: Clearing (views only — LogStore keeps history)

    func clearAllLogs() {
        clearAPILogs()
        clearConsoleLogs()
    }

    func clearAPILogs() {
        for s in sessions.values { s.apiLogs.removeAll() }
        inbox.dropPending { if case .api = $0 { return true } else { return false } }
        recount()
    }

    func clearConsoleLogs() {
        for s in sessions.values { s.consoleLogs.removeAll() }
        inbox.dropPending { if case .console = $0 { return true } else { return false } }
        recount()
    }

    func clearLogs(for id: String) {
        clearAPILogs(for: id)
        clearConsoleLogs(for: id)
    }

    func clearAPILogs(for id: String) {
        sessions[id]?.apiLogs.removeAll()
        recount()
    }

    func clearConsoleLogs(for id: String) {
        sessions[id]?.consoleLogs.removeAll()
        recount()
    }

    // MARK: Export / import (AC-21)

    enum ExportError: LocalizedError {
        case nothingToExport
        var errorDescription: String? { "No captured session to export yet. Connect a device first." }
    }

    /// HAR 1.2 of the selected device's sessions (every device when none is picked), from LogStore.
    /// SQLite work runs off the main actor (MEDIUM #3): a big store must not freeze the window.
    func exportHAR(maskAuthorization: Bool) async throws -> Data {
        let creator = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.0.0"
        if let d = selectedDevice, d.isImported, let archive = archives[d.id] {
            return await Task.detached(priority: .userInitiated) {
                archive.exportHAR(sessionIds: archive.sessions().map(\.id), creatorName: "TTBDebugPlus",
                                  creatorVersion: creator, maskAuthorization: maskAuthorization)
            }.value
        }
        let ids = selectedDevice.map(\.sessionIds) ?? sessions.values.filter { !$0.isImported }.flatMap(\.sessionIds)
        guard !ids.isEmpty else { throw ExportError.nothingToExport }
        let store = logStore
        return await Task.detached(priority: .userInitiated) {
            store.flush()
            return store.exportHAR(sessionIds: ids, creatorName: "TTBDebugPlus", creatorVersion: creator,
                                   maskAuthorization: maskAuthorization)
        }.value
    }

    /// The session to put in a `.ttbsession` file: the selected device's current one.
    var exportableSession: (id: UUID, suggestedName: String)? {
        guard let d = selectedDevice, !d.isImported, let sid = d.currentSessionId else { return nil }
        let stamp = Self.fileStamp.string(from: Date())
        let safe = d.displayName.replacingOccurrences(of: "/", with: "-")
        return (sid, "\(safe)_\(stamp).ttbsession")
    }

    func exportSession(_ id: UUID, to url: URL) async throws {
        let store = logStore
        try await Task.detached(priority: .userInitiated) {
            store.flush()
            try store.exportSession(id, to: url)
        }.value
    }

    /// Opens a `.ttbsession` read-only and shows it as an offline device.
    @discardableResult
    func importSession(from url: URL) async throws -> DeviceSession? {
        // Open, validate and read the archive off the main actor; only the view update runs here.
        let (archive, s, records) = try await Task.detached(priority: .userInitiated) {
            let archive = try LogStore.openArchive(url)
            guard let s = archive.sessions().first else {
                archive.close()
                throw LogStore.StoreError.noSuchSession
            }
            return (archive, s, archive.displayRecords(sessionId: s.id))
        }.value
        let key = s.id.uuidString
        archives[key]?.close()
        archives[key] = archive
        let device = DeviceSession(uuid: s.id, name: "\(s.deviceName ?? "Device") · \(url.deletingPathExtension().lastPathComponent)",
                                   isImported: true)
        device.currentSessionId = s.id
        device.sessionIds = [s.id]
        device.liveness = .disconnected(.stopped)
        for record in records { add(record, to: device) }
        sessions[key] = device
        trim(device)
        selectedDeviceId = key
        recount()
        return device
    }

    /// Closes an opened archive.
    func closeImported(_ id: String) {
        guard sessions[id]?.isImported == true else { return }
        archives.removeValue(forKey: id)?.close()
        sessions.removeValue(forKey: id)
        if importedSelection == id { importedSelection = nil }
        recount()
    }

    // MARK: Inbound

    private func apply(_ snapshots: [DeviceDirectory.Snapshot]) {
        let rows = DevicePickerModel.rows(snapshots, now: DeviceLink.uptime())
        for row in rows where !row.needsPairing {
            let device = session(for: row.id, name: row.name)
            device.name = row.name
            device.liveness = row.liveness
            device.chip = row.chip
            if let path = row.path { device.connectionChannel = ConnectionChannel(path: path) }
            if let ack = snapshots.first(where: { $0.deviceId == row.id && $0.helloAck != nil })?.helloAck {
                if device.helloAck != ack { device.helloAck = ack }
                noteSession(ack.sessionId, on: device)
            }
        }
        // A device the directory dropped (forgotten): keep its logs, show it offline.
        let seen = Set(rows.map(\.id))
        for device in sessions.values where !device.isImported && !seen.contains(device.uuid) {
            device.liveness = .disconnected(.stopped)
            device.chip = nil
        }
        uiNow = Date()
    }

    private func sessionStarted(_ deviceId: UUID, _ ack: Wire.HelloAck, _ path: TransportPath?) {
        let device = session(for: deviceId, name: ack.deviceName)
        device.helloAck = ack
        if let path { device.connectionChannel = ConnectionChannel(path: path) }
        noteSession(ack.sessionId, on: device)
    }

    private func noteSession(_ sid: UUID, on device: DeviceSession) {
        if device.currentSessionId != sid { device.currentSessionId = sid }
        if !device.sessionIds.contains(sid) { device.sessionIds.append(sid) }
    }

    private func session(for deviceId: UUID, name: String) -> DeviceSession {
        let key = deviceId.uuidString
        if let s = sessions[key] { return s }
        let s = DeviceSession(uuid: deviceId, name: name)
        sessions[key] = s
        return s
    }

    private func drain() {
        let batch = inbox.take()
        guard !batch.isEmpty else { return }
        var touched: Set<String> = []
        for (deviceId, record) in batch {
            let device = session(for: deviceId, name: "iPhone")
            add(record, to: device)
            touched.insert(device.id)
        }
        for id in touched { if let d = sessions[id] { trim(d); d.lastChange = Date() } }
        recount()
        uiNow = Date()
    }

    private func add(_ record: DisplayRecord, to device: DeviceSession) {
        switch record {
        case .api(let a): device.apiLogs.append(a)
        case .console(let lines): device.consoleLogs.append(contentsOf: lines)
        case .perf(let p):
            device.latestPerformance = p
            totalPerformanceMetrics += 1
        case .deviceInfo(let i): device.deviceInfo = i
        }
    }

    private func trim(_ d: DeviceSession) {
        if d.apiLogs.count > Self.apiCap { d.apiLogs.removeFirst(min(Self.apiDrop, d.apiLogs.count - Self.apiCap + Self.apiDrop)) }
        if d.consoleLogs.count > Self.consoleCap {
            d.consoleLogs.removeFirst(min(Self.consoleDrop, d.consoleLogs.count - Self.consoleCap + Self.consoleDrop))
        }
    }

    private func recount() {
        let api = sessions.values.reduce(0) { $0 + $1.apiLogs.count }
        let console = sessions.values.reduce(0) { $0 + $1.consoleLogs.count }
        if api != totalAPILogs { totalAPILogs = api }
        if console != totalConsoleLogs { totalConsoleLogs = console }
    }

    private func handle(_ message: WireMessage, from deviceId: UUID, at date: Date) {
        guard let device = sessions[deviceId.uuidString] else { return }
        switch message.type {
        case .screenshotChunk:
            if let frame = ScreenFrame(chunk: message.body, receivedAt: date.timeIntervalSince1970 * 1000) {
                device.latestScreenshot = frame
            }
        case .commandResult:
            if let result = try? Wire.decode(Wire.CommandResult.self, from: message.body) {
                device.lastCommandResult = result
            }
        default:
            break
        }
    }
}

// MARK: - Inbox (directory queue → main actor)

/// Records waiting for the main actor, plus the last seq seen per app session so a replayed
/// record is written and shown once.
private final class RecordInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(UUID, DisplayRecord)] = []
    private var scheduled = false
    private var lastSeq: [UUID: UInt64] = [:]

    func isNew(_ r: DeviceLink.Record) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last = lastSeq[r.sessionId], r.seq <= last { return false }
        lastSeq[r.sessionId] = r.seq
        return true
    }

    /// true when the caller must schedule a drain.
    func push(_ deviceId: UUID, _ record: DisplayRecord) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending.append((deviceId, record))
        if scheduled { return false }
        scheduled = true
        return true
    }

    func take() -> [(UUID, DisplayRecord)] {
        lock.lock(); defer { lock.unlock() }
        scheduled = false
        let out = pending
        pending.removeAll(keepingCapacity: true)
        return out
    }

    func dropPending(where match: (DisplayRecord) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        pending.removeAll { match($0.1) }
    }
}

// MARK: - Settings file

/// Connection settings kept in Application Support (no UserDefaults in new code).
struct ConnectionSettings: Codable, Equatable {
    var relayURL: String?
    /// This Mac hosts the relay hub.
    var hostRelay: Bool?
    var relayHostPort: Int?

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("TTBDebugPlus/connection.json")
    }

    static func load(from url: URL = fileURL) -> ConnectionSettings {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(ConnectionSettings.self, from: data) else { return ConnectionSettings() }
        return s
    }

    func save(to url: URL = Self.fileURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: url, options: .atomic) }
    }
}
