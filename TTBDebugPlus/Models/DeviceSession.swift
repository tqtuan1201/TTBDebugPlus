//
//  DeviceSession.swift
//  TTBDebugPlus — D3: one device as the Console / Network / Device / Performance views see it.
//
//  Filled by `DeviceDataStore`: identity and link state from `SessionController` snapshots,
//  records from `SessionController.onRecord` (already written to LogStore). A session opened
//  from a `.ttbsession` archive is the same shape with `isImported` set.
//

import Foundation
import Observation

@Observable
@MainActor
final class DeviceSession: Identifiable, Hashable {
    /// The device id (uuidString) — what views and selection use.
    nonisolated let id: String
    nonisolated let uuid: UUID
    let isImported: Bool

    var name: String
    var helloAck: Wire.HelloAck?
    var deviceInfo: Wire.DeviceInfo?
    var liveness: LivenessState?
    var chip: ConnectionChipModel?
    /// The path last seen (kept while offline so the badge shows how it was reached).
    var connectionChannel: ConnectionChannel = .usb
    /// The app session the records below come from.
    var currentSessionId: UUID?
    /// Every app session seen for this device since the Mac app started.
    var sessionIds: [UUID] = []
    let firstSeen: Date
    var lastChange: Date

    var apiLogs: [APIRecord] = []
    var consoleLogs: [ConsoleLine] = []
    var latestScreenshot: ScreenFrame?
    var latestPerformance: PerfSample?
    var lastCommandResult: Wire.CommandResult?

    init(uuid: UUID, name: String, isImported: Bool = false, now: Date = Date()) {
        self.uuid = uuid
        self.id = uuid.uuidString
        self.name = name
        self.isImported = isImported
        self.firstSeen = now
        self.lastChange = now
    }

    // MARK: What the views print

    var displayName: String { helloAck?.deviceName ?? name }

    var deviceModelString: String {
        let model = (helloAck?.model ?? deviceInfo?.model)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !model.isEmpty { return model }
        return isSimulator ? "iOS Simulator" : "iPhone"
    }

    var osVersionString: String { helloAck?.osVersion ?? deviceInfo?.osVersion ?? "Unknown" }

    /// The app's bundle id (the Wire hello carries no display name).
    var appNameString: String { helloAck?.appInfo.bundleId ?? "Unknown App" }

    var appVersionString: String? {
        helloAck.map { "\($0.appInfo.version) (\($0.appInfo.build))" }
    }

    /// "1.2 (34)", or "—" before the hello.
    var appVersionText: String { appVersionString ?? "—" }

    /// The hello carries no SDK version; the link speaks Wire v1 (PROTOCOL.md).
    var sdkVersionString: String { helloAck == nil ? "—" : "Wire v1" }

    /// "390×844pt" from the last deviceInfo record.
    var screenResolutionText: String {
        guard let s = deviceInfo?.screen else { return "—" }
        return "\(s.w)×\(s.h)pt"
    }

    var isSimulator: Bool { helloAck?.isSimulator ?? (connectionChannel == .simulator) }

    /// The link is up (the app may be in the background or hung, but the Mac reaches it).
    var isOnline: Bool {
        switch liveness?.kind {
        case .live?, .background?, .hang?: return true
        default: return false
        }
    }

    /// Reachable but not healthy: the app's main thread is stuck, or it is in the background.
    var isLinkWarning: Bool {
        switch liveness?.kind {
        case .hang?, .background?: return true
        default: return false
        }
    }

    var shortId: String { String(id.prefix(8)).uppercased() }

    // MARK: Hashable

    nonisolated static func == (lhs: DeviceSession, rhs: DeviceSession) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
