//
//  ConnectionChannel.swift
//  TTBDebugPlus — the badge for the path a device is reached on (USB, Simulator, LAN, Relay).
//  D3: moved out of the old DeviceSession; the old Bonjour channel is gone.
//

import Foundation

enum ConnectionChannel: Equatable {
    case usb
    case simulator
    case lan
    /// `isRemoteView`: the device is reached through a relay on the internet.
    case relay(isRemoteView: Bool)

    init(path: TransportPath) {
        switch path {
        case .usb: self = .usb
        case .simulator: self = .simulator
        case .lan: self = .lan
        case .relay: self = .relay(isRemoteView: true)
        }
    }

    var badgeLabel: String {
        switch self {
        case .usb: return "USB"
        case .simulator: return "Simulator"
        case .lan: return "LAN"
        case .relay(let isRemoteView): return isRemoteView ? "Relay Remote" : "Relay"
        }
    }

    /// Full sentence for places with room (Connection Health, tooltips).
    var fullDescription: String {
        switch self {
        case .usb: return "USB cable"
        case .simulator: return "Simulator on this Mac"
        case .lan: return "Local network (LAN)"
        case .relay(let isRemoteView): return isRemoteView ? "Relay over the internet" : "Relay"
        }
    }

    var badgeIcon: String {
        switch self {
        case .usb: return "cable.connector"
        case .simulator: return "macbook.and.iphone"
        case .lan: return "antenna.radiowaves.left.and.right"
        case .relay(let isRemoteView): return isRemoteView ? "globe" : "arrow.triangle.2.circlepath"
        }
    }
}
