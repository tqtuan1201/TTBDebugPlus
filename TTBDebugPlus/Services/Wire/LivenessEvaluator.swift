//
//  LivenessEvaluator.swift
//  DebugCore — 2-TECH_DESIGN.md §5 (pure function, Mac side)
//

import Foundation

enum DisconnectReason: Equatable, Sendable {
    case appExited
    case cableUnplugged
    case macAsleep
    case stopped
    case pairRequired
    case clockSkew
    case authFailed
    case protoMismatch
    case noResponse

    init?(bye reason: Wire.Bye.Reason) {
        switch reason {
        case .stopped: self = .stopped
        case .pairRequired: self = .pairRequired
        case .clockSkew: self = .clockSkew
        case .badHmac: self = .authFailed
        case .protoMismatch: self = .protoMismatch
        case .suspended, .busy, .badSession: return nil
        }
    }

    var displayTitle: String {
        switch self {
        case .appExited: return "App exited"
        case .cableUnplugged: return "Cable unplugged"
        case .macAsleep: return "Mac asleep"
        case .stopped: return "Stopped by app"
        case .pairRequired: return "Pairing required"
        case .clockSkew: return "Clock out of sync"
        case .authFailed: return "Authentication failed"
        case .protoMismatch: return "Protocol mismatch"
        case .noResponse: return "No response"
        }
    }
}

enum LivenessState: Equatable, Sendable {
    case live(link: WireLink?)
    case background(since: TimeInterval?)
    case hang(lagMs: Int)
    case paused(for: TimeInterval)
    case reconnecting(for: TimeInterval)
    case disconnected(DisconnectReason)

    enum Kind: String, CaseIterable, Sendable {
        case live, background, hang, paused, reconnecting, disconnected
    }

    var kind: Kind {
        switch self {
        case .live: return .live
        case .background: return .background
        case .hang: return .hang
        case .paused: return .paused
        case .reconnecting: return .reconnecting
        case .disconnected: return .disconnected
        }
    }

    /// Chip title (7-DESIGN-AUDIT §1). English UI strings.
    var displayTitle: String {
        switch kind {
        case .live: return "Live"
        case .background: return "App in background"
        case .hang: return "Main thread hang"
        case .paused: return "Paused"
        case .reconnecting: return "Reconnecting"
        case .disconnected: return "Disconnected"
        }
    }

    /// Re-dialling is pointless only in these states (user action needed).
    var shouldRetry: Bool {
        if case .disconnected = self { return false }
        return true
    }
}

struct LivenessInput: Equatable, Sendable {
    /// Every path to the device has failed (connection lost, not yet back).
    var transportFailed = false
    /// Seconds since the transport failed. Ignored when `transportFailed == false`.
    var reconnectElapsed: TimeInterval = 0
    /// usbmux reported `Detached` and no LAN/relay path is known.
    var usbDetachedNoOtherPath = false
    /// Last `bye` received on the current session, if any.
    var lastBye: Wire.Bye.Reason?
    /// Best guess of why the transport failed (ECONNRESET → appExited, sleep notification → macAsleep).
    var failureReason: DisconnectReason?
    var pongAge: TimeInterval = 0
    var heartbeatAge: TimeInterval = 0
    var mainLagMs = 0
    var appState: Wire.AppState = .active
    var backgroundSince: TimeInterval?
    var link: WireLink?
}

enum LivenessEvaluator {
    static let reconnectWindow: TimeInterval = 30
    static let staleAfter: TimeInterval = 3
    static let hangLagMs = 500

    /// Order of checks (2-TECH_DESIGN §5). Every input maps to exactly one state.
    static func evaluate(_ i: LivenessInput) -> LivenessState {
        // 1. Disconnected
        if let bye = i.lastBye, let reason = DisconnectReason(bye: bye) { return .disconnected(reason) }
        if i.usbDetachedNoOtherPath { return .disconnected(.cableUnplugged) }
        // 3 (before 1/2 for suspend): app closed the link on purpose when it was suspended.
        if i.lastBye == .suspended { return .background(since: i.backgroundSince) }
        if i.transportFailed {
            if i.reconnectElapsed > reconnectWindow { return .disconnected(i.failureReason ?? .noResponse) }
            // 2. Reconnecting
            return .reconnecting(for: i.reconnectElapsed)
        }
        // 3. Background
        if i.appState == .background { return .background(since: i.backgroundSince) }
        // 4. Paused — both signals stale; never closes the connection.
        if i.pongAge > staleAfter, i.heartbeatAge > staleAfter { return .paused(for: i.heartbeatAge) }
        // 5. Main thread hang
        if i.heartbeatAge <= staleAfter, i.mainLagMs > hangLagMs { return .hang(lagMs: i.mainLagMs) }
        // 6. Live
        return .live(link: i.link)
    }
}
