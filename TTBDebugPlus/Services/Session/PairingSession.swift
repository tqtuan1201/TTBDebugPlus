//
//  PairingSession.swift
//  DebugCore — D2 (AC-8, AC-27; 7-DESIGN-AUDIT §3.3): the QR the Mac shows and where it is.
//
//  The Mac makes the secret, puts it in the QR and keeps it: the phone reads it off the
//  screen, and from then on both only ever send HMACs made with it (PROTOCOL §6.3). Nothing
//  here touches the network; `SessionController` drives the phases.
//
//  waiting → handshaking → paired (the sheet closes after 1 s)
//          ↘ failed (message, "Try again") · expired after 5 min ("Refresh code")
//

import Foundation

struct PairingSession: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// QR on screen, no phone seen yet.
        case waiting
        /// An unpaired phone showed up on the LAN while the QR is up.
        case handshaking(name: String)
        case paired(deviceId: UUID, name: String)
        case failed(message: String)
        case expired
    }

    var uri: PairingURI
    var phase: Phase = .waiting

    /// The sheet closes this long after `paired`.
    static let closeDelay: TimeInterval = 1

    /// - Parameter now: wall clock; the QR carries Unix seconds.
    static func start(macId: UUID, macName: String, relay: URL?, now: Date = Date(),
                      secret: Data = SessionCrypto.makePairingSecret()) -> PairingSession {
        let expires = Int64(now.timeIntervalSince1970 + PairingURI.lifetime)
        return PairingSession(uri: PairingURI(macId: macId, macName: macName, secret: secret,
                                              expiresAt: expires, relay: relay))
    }

    /// Seconds left before the QR stops working.
    func remaining(now: Date = Date()) -> TimeInterval {
        max(0, TimeInterval(uri.expiresAt) - now.timeIntervalSince1970)
    }

    /// The QR still accepts a scan (waiting, handshaking, or failed but not expired).
    var isOpen: Bool {
        switch phase {
        case .waiting, .handshaking, .failed: return true
        case .paired, .expired: return false
        }
    }

    /// "4:59".
    static func countdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    /// Why a dial during pairing cannot succeed until the user acts; nil for reasons that only
    /// mean "not scanned yet" (`authFailed`, `pairRequired`) or are not about pairing.
    static func failureMessage(_ reason: DisconnectReason) -> String? {
        switch reason {
        case .clockSkew: return "The iPhone clock is off by more than 60 s. Set it to automatic time and try again."
        case .protoMismatch: return "The app and this Mac speak different DebugKit versions. Update both and try again."
        default: return nil
        }
    }
}
