//
//  ConnectionPresentation.swift
//  DebugCore — D1 (AC-29): what the toolbar chip and the device picker show.
//
//  Pure values, no SwiftUI/AppKit, so `swift test` covers every state. The views in
//  `Views/Shared/ConnectionStatusChip.swift` and `Views/Sidebar/DevicePickerView.swift`
//  only turn these into tokens (7-DESIGN-AUDIT §3.1, §3.2).
//

import Foundation

/// Severity axis of the chip. The view maps it to `TTBannerKind` / colour tokens.
enum ConnectionTone: String, Equatable, Sendable {
    case success, info, warning, neutral, error
}

/// The toolbar chip for one device (7-DESIGN-AUDIT §3.1).
struct ConnectionChipModel: Equatable, Sendable {
    enum Glyph: Equatable, Sendable {
        /// Filled dot (Live).
        case dot
        /// An SF Symbol name.
        case symbol(String)
        /// A small progress spinner (Reconnecting). Reduce Motion swaps it for a static symbol.
        case spinner
    }

    var kind: LivenessState.Kind?
    var tone: ConnectionTone
    var glyph: Glyph
    /// Short state name ("Live", "Paused"…), from `LivenessState.displayTitle`.
    var title: String
    /// Text after the title ("812 ms", "Breakpoint? · 12s", "Cable unplugged"), nil when none.
    var detail: String?
    /// Path shown as a `ChannelChip` next to the pill (Live only).
    var path: TransportPath?
    /// VoiceOver value; the label is always "Connection".
    var accessibilityValue: String
    /// Background only: the `DeviceLink.uptime()` stamp the detail counts from. The view
    /// re-reads `at(now:)` on a clock while it is set; nothing new arrives from a suspended app.
    var countsFrom: TimeInterval? = nil
    /// AC-31: the full "why / what to check" sentence (tooltip, VoiceOver); nil when the
    /// short `detail` already says it all.
    var reason: String? = nil

    static let accessibilityLabel = "Connection"
    /// Symbol shown in place of the spinner when Reduce Motion is on.
    static let reducedMotionReconnectSymbol = "arrow.triangle.2.circlepath"

    /// "Title · detail" — what the pill reads.
    var text: String { detail.map { "\(title) · \($0)" } ?? title }

    /// AC-31: a chip that has spun past `ConnectingClock.threshold` stops looking like it is
    /// still making progress: warning tone, a static glyph, "No answer · 45s", and the
    /// per-path hint as `reason`. Unchanged while it spins under the threshold or does not spin.
    func stalled(path: TransportPath?, waited: TimeInterval?) -> ConnectionChipModel {
        guard ConnectingClock.spins(self), let waited,
              let hint = ConnectingClock.hint(path: path, waited: waited) else { return self }
        var m = self
        m.tone = .warning
        m.glyph = .symbol("exclamationmark.circle.fill")
        m.detail = "No answer · \(ConnectionFormat.short(waited))"
        m.reason = hint
        m.accessibilityValue = "\(title), \(hint)"
        return m
    }

    /// The same chip with its count read at `now`; unchanged when it does not count.
    func at(now: TimeInterval) -> ConnectionChipModel {
        guard let countsFrom else { return self }
        let elapsed = max(0, now - countsFrom)
        var m = self
        m.detail = ConnectionFormat.short(elapsed)
        m.accessibilityValue = "\(title), \(ConnectionFormat.spoken(elapsed))"
        return m
    }

    /// - Parameters:
    ///   - liveness: nil while the first dial is still running.
    ///   - now: `DeviceLink.uptime()`, the clock `background(since:)` is stamped with.
    static func make(liveness: LivenessState?, activePath: TransportPath?, now: TimeInterval) -> ConnectionChipModel {
        guard let liveness else {
            return .init(kind: nil, tone: .neutral, glyph: .spinner, title: "Connecting", detail: nil,
                         path: activePath, accessibilityValue: "Connecting")
        }
        let kind = liveness.kind
        let title = liveness.displayTitle
        switch liveness {
        case .live(let link):
            let path = link.map(TransportPath.init(link:)) ?? activePath
            let over = path.map { " over \($0.displayTitle)" } ?? ""
            return .init(kind: kind, tone: .success, glyph: .dot, title: title, detail: nil,
                         path: path, accessibilityValue: "\(title)\(over)")
        case .background(let since):
            let elapsed = since.map { max(0, now - $0) }
            return .init(kind: kind, tone: .info, glyph: .symbol("moon.fill"), title: title,
                         detail: elapsed.map(ConnectionFormat.short),
                         path: nil,
                         accessibilityValue: elapsed.map { "\(title), \(ConnectionFormat.spoken($0))" } ?? title,
                         countsFrom: since)
        case .hang(let lagMs):
            return .init(kind: kind, tone: .warning, glyph: .symbol("exclamationmark.triangle.fill"), title: title,
                         detail: "\(lagMs) ms", path: nil,
                         accessibilityValue: "\(title), \(lagMs) milliseconds")
        case .paused(let duration):
            return .init(kind: kind, tone: .warning, glyph: .symbol("pause.circle.fill"), title: title,
                         detail: "Breakpoint? · \(ConnectionFormat.short(duration))", path: nil,
                         accessibilityValue: "\(title), likely at a breakpoint, \(ConnectionFormat.spoken(duration))")
        case .reconnecting(let duration):
            return .init(kind: kind, tone: .neutral, glyph: .spinner, title: title,
                         detail: ConnectionFormat.short(duration), path: nil,
                         accessibilityValue: "\(title), \(ConnectionFormat.spoken(duration))")
        case .disconnected(let reason):
            return .init(kind: kind, tone: .error, glyph: .symbol("xmark.circle.fill"), title: title,
                         detail: reason.displayTitle, path: nil,
                         accessibilityValue: "\(title), \(reason.displayTitle.lowercased())")
        }
    }
}

extension TransportPath {
    init(link: WireLink) {
        switch link {
        case .usb: self = .usb
        case .simulator: self = .simulator
        case .lan: self = .lan
        case .relay: self = .relay
        }
    }

    var displayTitle: String {
        switch self {
        case .usb: return "USB"
        case .simulator: return "Simulator"
        case .lan: return "LAN"
        case .relay: return "Relay"
        }
    }
}

enum ConnectionFormat {
    /// "4s", "2m", "1h" — monospaced sub-text in the chip.
    static func short(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h"
    }

    /// Seconds until `short(elapsed)` reads differently: the next second under a minute, the
    /// next minute under an hour, then the next hour. Lets a counting chip redraw only then.
    static func nextChange(after elapsed: TimeInterval) -> TimeInterval {
        let e = max(0, elapsed)
        let step: TimeInterval = e < 60 ? 1 : (e < 3600 ? 60 : 3600)
        let left = step - e.truncatingRemainder(dividingBy: step)
        return left > 0.001 ? left : step
    }

    /// "12 seconds", "1 minute" — VoiceOver.
    static func spoken(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if s < 60 { return unit(s, "second") }
        if s < 3600 { return unit(s / 60, "minute") }
        return unit(s / 3600, "hour")
    }

    /// Cuts the middle out of a long name: "Dev iPhone…Pro Max" (7-DESIGN-AUDIT §3.2, 40 chars).
    static func middleTruncated(_ text: String, max limit: Int = 40) -> String {
        guard text.count > limit, limit >= 3 else { return text }
        let keep = limit - 1 // one character for the ellipsis
        let head = (keep + 1) / 2
        let tail = keep - head
        return String(text.prefix(head)) + "…" + String(text.suffix(tail))
    }
}

/// One row of the device picker (7-DESIGN-AUDIT §3.2).
struct DevicePickerRow: Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// "iOS 18.2", nil before the handshake.
    var osText: String?
    /// The path the chip shows: the live one, else the best one seen.
    var path: TransportPath?
    /// Every path the device is seen on, best first.
    var paths: [TransportPath]
    var chip: ConnectionChipModel
    /// An unpaired LAN device: the row shows "Pair…" instead of the status chip.
    var needsPairing: Bool
    /// A pairing secret is stored for it (Connection Health offers Unpair).
    var paired: Bool
    /// The primary snapshot's state, nil while the first dial runs.
    var liveness: LivenessState?
    /// 1…9 for ⌃⌘1…⌃⌘9, nil past the ninth row.
    var shortcut: Int?
    /// The Simulator's UDID when the device runs in one (AC-5: "name + UDID").
    var simUDID: String? = nil
}

enum DevicePickerModel {
    static let shortcutCount = 9

    /// One row per `deviceId` (several snapshots of one device merge), order kept from input.
    /// The merged row keeps the snapshot on the best path: USB > Simulator > LAN > Relay.
    static func rows(_ snapshots: [DeviceDirectory.Snapshot], now: TimeInterval) -> [DevicePickerRow] {
        var order: [UUID] = []
        var groups: [UUID: [DeviceDirectory.Snapshot]] = [:]
        for s in snapshots {
            if groups[s.deviceId] == nil { order.append(s.deviceId) }
            groups[s.deviceId, default: []].append(s)
        }
        return order.enumerated().map { index, id in
            let group = groups[id] ?? []
            let primary = group.min { rank($0) < rank($1) } ?? group[0]
            let paths = Array(Set(group.flatMap(\.paths) + group.compactMap(\.activePath))).sorted()
            let path = primary.activePath ?? paths.first
            let paired = group.contains(where: \.paired)
            let name = primary.helloAck?.deviceName ?? primary.name
            return DevicePickerRow(
                id: id,
                name: ConnectionFormat.middleTruncated(name),
                osText: primary.helloAck.map { "iOS \($0.osVersion)" },
                path: path,
                paths: paths,
                chip: ConnectionChipModel.make(liveness: primary.liveness, activePath: path, now: now),
                needsPairing: !paired && (path?.isRemote ?? false),
                paired: paired,
                liveness: primary.liveness,
                shortcut: index < shortcutCount ? index + 1 : nil,
                simUDID: group.lazy.compactMap(\.simUDID).first)
        }
    }

    /// Keeps the current pick while it still exists; a lone usable device is picked for you
    /// (a row that still needs pairing is never auto-picked: it has nothing to show yet).
    static func selection(current: UUID?, rows: [DevicePickerRow]) -> UUID? {
        if let current, rows.contains(where: { $0.id == current }) { return current }
        let usable = rows.filter { !$0.needsPairing }
        return usable.count == 1 ? usable[0].id : nil
    }

    /// Live path first, then the best path seen; a device with no path sorts last.
    private static func rank(_ s: DeviceDirectory.Snapshot) -> Int {
        (s.activePath ?? TransportPath.best(s.paths))?.rawValue ?? Int.max
    }
}

// MARK: - Stalled dial (AC-31)

/// No spinner runs longer than 30 s without saying why (AC-31). Tracks since when each
/// device has been Connecting / Reconnecting and words a reason per path after the threshold.
struct ConnectingClock: Equatable, Sendable {
    static let threshold: TimeInterval = 30

    private(set) var since: [UUID: TimeInterval] = [:]

    /// Starts the clock for rows that spin, stops it for the rest.
    mutating func update(_ rows: [DevicePickerRow], now: TimeInterval) {
        var next: [UUID: TimeInterval] = [:]
        for row in rows where Self.spins(row.chip) {
            next[row.id] = since[row.id] ?? now
        }
        since = next
    }

    /// Seconds spent spinning, nil when the row does not spin.
    func waited(_ id: UUID, now: TimeInterval) -> TimeInterval? {
        since[id].map { max(0, now - $0) }
    }

    static func spins(_ chip: ConnectionChipModel) -> Bool {
        chip.kind == nil || chip.kind == .reconnecting
    }

    /// What to check, once the spinner has run `threshold` seconds; nil before.
    static func hint(path: TransportPath?, waited: TimeInterval) -> String? {
        guard waited >= threshold else { return nil }
        switch path {
        case .usb?: return "No answer over USB yet — check the app is running and the iPhone is unlocked"
        case .simulator?: return "No answer from the Simulator yet — check the app is still running"
        case .lan?: return "No answer over Wi-Fi yet — check both are on the same network and the app is open"
        case .relay?: return "No answer through the relay yet — check the relay address and that the app is open"
        case nil: return "No answer yet — check the app is running"
        }
    }
}

// MARK: - Connection Health banners (7-DESIGN-AUDIT §3.4)

/// One banner on Connection Health; the view owns the words and the action.
enum HealthBanner: Hashable, Sendable {
    /// EC-1: a USB device is attached but has not trusted this Mac.
    case untrustedUSB
    /// AC-8: a device seen on Wi-Fi / relay needs the QR before it can connect.
    case needsPairing(UUID)
    /// EC-4: the device clock is more than 60 s off; the handshake refuses it.
    case clockSkew(UUID)

    static func make(rows: [DevicePickerRow], untrustedUSB: Int) -> [HealthBanner] {
        var out: [HealthBanner] = []
        if untrustedUSB > 0 { out.append(.untrustedUSB) }
        if let row = rows.first(where: \.needsPairing) { out.append(.needsPairing(row.id)) }
        for row in rows where row.liveness == .disconnected(.clockSkew) { out.append(.clockSkew(row.id)) }
        return out
    }
}
