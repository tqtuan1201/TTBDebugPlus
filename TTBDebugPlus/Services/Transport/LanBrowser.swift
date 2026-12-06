//
//  LanBrowser.swift
//  DebugCore — 2-TECH_DESIGN.md §2.4, PROTOCOL.md §2.3: devices on the local network
//
//  The device's LAN listener is published only through Bonjour `_ttbdebug._tcp` with
//  TXT `{did, v}`. The Mac browses (no port scan on LAN), keeps services whose TXT is
//  valid, and marks each one paired or not. Only paired devices are connected; the
//  others show in the picker as "Chưa ghép" (the device would answer `bye{pairRequired}`).
//

import Foundation
import Network

/// State is confined to `queue`; `services` is lock-protected.
final class LanBrowser: @unchecked Sendable {
    static let serviceType = "_ttbdebug._tcp"
    static let protocolVersion = "1"

    struct Service: Equatable, Sendable {
        /// Bonjour instance name (the device name the app advertised).
        let name: String
        let deviceId: UUID
        let endpoint: NWEndpoint
        /// Interfaces the result was seen on (e.g. `en0`), for `InterfacePreferences`.
        let interfaces: [String]
        let paired: Bool
    }

    struct TXT: Equatable, Sendable {
        let deviceId: UUID
        let version: String
    }

    /// TXT `{did: <UUID>, v: "1"}`. Anything else (missing key, bad UUID, other version) → nil.
    static func parseTXT(_ record: [String: String]) -> TXT? {
        guard let v = record["v"], v == protocolVersion,
              let raw = record["did"], let did = UUID(uuidString: raw) else { return nil }
        return TXT(deviceId: did, version: v)
    }

    /// One raw browse result, decoupled from `NWBrowser.Result` for tests.
    struct RawResult: Sendable {
        let endpoint: NWEndpoint
        let txt: [String: String]
        let interfaces: [String]
    }

    /// Valid results, marked paired or not, one per `deviceId` (several interfaces of the
    /// same device collapse into one row), sorted by name.
    static func services(from results: [RawResult], isPaired: (UUID) -> Bool) -> [Service] {
        var byDevice: [UUID: Service] = [:]
        for r in results {
            guard let txt = parseTXT(r.txt) else { continue }
            let name: String
            if case .service(let n, _, _, _) = r.endpoint { name = n } else { name = "\(r.endpoint)" }
            if let existing = byDevice[txt.deviceId] {
                let merged = Array(Set(existing.interfaces + r.interfaces)).sorted()
                byDevice[txt.deviceId] = Service(name: existing.name, deviceId: txt.deviceId, endpoint: existing.endpoint,
                                                 interfaces: merged, paired: existing.paired)
            } else {
                byDevice[txt.deviceId] = Service(name: name, deviceId: txt.deviceId, endpoint: r.endpoint,
                                                 interfaces: r.interfaces.sorted(), paired: isPaired(txt.deviceId))
            }
        }
        return byDevice.values.sorted { ($0.name, $0.deviceId.uuidString) < ($1.name, $1.deviceId.uuidString) }
    }

    var onChange: (([Service]) -> Void)?
    /// Browser state (`.failed` when local network access is denied, etc.).
    var onState: ((NWBrowser.State) -> Void)?

    let queue: DispatchQueue
    private let isPaired: (UUID) -> Bool
    private let domain: String?
    private var browser: NWBrowser?
    private var raw: [RawResult] = []
    private let lock = NSLock()
    private var _services: [Service] = []

    /// `isPaired` is asked on `queue` for each new device (backed by the Mac's pairing store).
    init(isPaired: @escaping (UUID) -> Bool, domain: String? = nil,
         queue: DispatchQueue = DispatchQueue(label: "ttb.lan-browser")) {
        self.isPaired = isPaired
        self.domain = domain
        self.queue = queue
    }

    var services: [Service] { lock.withLock { _services } }

    func start() {
        queue.async { [weak self] in
            guard let self, self.browser == nil else { return }
            let params = NWParameters()
            params.includePeerToPeer = false
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: self.domain), using: params)
            browser.stateUpdateHandler = { [weak self] state in self?.onState?(state) }
            browser.browseResultsChangedHandler = { [weak self] results, _ in self?.resultsChanged(results) }
            self.browser = browser
            browser.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            self.raw = []
            self.publish()
        }
    }

    /// Re-reads the pairing state (after a QR pairing or an unpair).
    func refreshPairing() {
        queue.async { self.publish() }
    }

    private func resultsChanged(_ results: Set<NWBrowser.Result>) {
        raw = results.map { r in
            var txt: [String: String] = [:]
            if case .bonjour(let record) = r.metadata { txt = record.dictionary }
            return RawResult(endpoint: r.endpoint, txt: txt, interfaces: r.interfaces.map(\.name))
        }
        publish()
    }

    private func publish() {
        let next = Self.services(from: raw, isPaired: isPaired)
        let changed = lock.withLock { () -> Bool in
            defer { _services = next }
            return _services != next
        }
        if changed { onChange?(next) }
    }
}
