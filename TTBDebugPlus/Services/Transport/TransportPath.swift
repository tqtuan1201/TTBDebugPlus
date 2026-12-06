//
//  TransportPath.swift
//  DebugCore — 2-TECH_DESIGN.md §2: the four ways the Mac reaches a device
//

import Foundation

/// How a device row is reached. When one device shows up on several paths at once,
/// `DeviceDirectory` keeps the best one: USB > Simulator > LAN > Relay.
enum TransportPath: Int, CaseIterable, Comparable, Sendable {
    case usb = 0
    case simulator = 1
    case lan = 2
    case relay = 3

    static func < (lhs: TransportPath, rhs: TransportPath) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The best path of a set (lowest rank), nil when empty.
    static func best<S: Sequence>(_ paths: S) -> TransportPath? where S.Element == TransportPath { paths.min() }

    /// PROTOCOL §6.3: LAN and relay carry an HMAC on every frame and need a QR pairing.
    var isRemote: Bool { self == .lan || self == .relay }
}
