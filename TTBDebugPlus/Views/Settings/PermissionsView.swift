//
//  PermissionsView.swift
//  DebugKit
//
//  Created by TuanTruong on 2026-03-29.
//  Settings tab showing permission status and system settings links
//

import SwiftUI
import AppKit

struct PermissionsView: View {
    @Environment(DeviceDataStore.self) var dataStore

    /// A device reached over Wi-Fi proves the browse works; otherwise macOS may still be
    /// asking, or access was denied (USB and Simulator do not need it).
    private var lanDeviceOnline: Bool {
        dataStore.onlineDevices.contains { $0.connectionChannel == .lan }
    }

    private var localNetworkStatusText: String {
        if lanDeviceOnline {
            return "Active — a paired device is connected over Wi-Fi"
        }
        return "Needed only for Wi-Fi devices. USB and Simulator work without it."
    }
    
    var body: some View {
        Form {
            // Local Network
            Section("Local Network") {
                HStack(spacing: TTSpacing.md) {
                    permissionIcon(granted: lanDeviceOnline)
                    
                    VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                        Text("Local Network Access")
                            .font(.body)
                        
                        Text(localNetworkStatusText)
                            .font(.caption)
                            .foregroundColor(.ttTextSecondary)
                    }
                    
                    Spacer()
                    
                    Button("Open Settings") {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
                    }
                    .font(.caption)
                }
                
                Text("DebugKit uses the local network to find paired iOS devices on the same Wi-Fi (Bonjour _ttbdebug._tcp). It never accepts connections from the network: the device listens, the Mac connects.")
                    .font(.caption)
                    .foregroundColor(.ttTextSecondary)
            }
            
            // Network & Firewall
            Section("Firewall") {
                HStack(spacing: TTSpacing.md) {
                    Image(systemName: "flame.fill")
                        .foregroundColor(.ttWarning)
                        .frame(width: 20)
                    
                    VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                        Text("Firewall Configuration")
                            .font(.body)
                        
                        Text("If the firewall is enabled, ensure DebugKit is allowed to receive incoming connections.")
                            .font(.caption)
                            .foregroundColor(.ttTextSecondary)
                    }
                    
                    Spacer()
                    
                    Button("Open Firewall") {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Firewall")
                    }
                    .font(.caption)
                }
            }
            
            // Sandbox Info
            Section("App Sandbox") {
                VStack(alignment: .leading, spacing: TTSpacing.sm) {
                    permissionRow(
                        icon: "network",
                        title: "Network Server",
                        description: "Local connections only: the USB bridge and the built-in relay",
                        granted: true
                    )
                    
                    permissionRow(
                        icon: "globe",
                        title: "Network Client",
                        description: "Outgoing connections",
                        granted: true
                    )
                    
                    permissionRow(
                        icon: "folder",
                        title: "User-Selected Files",
                        description: "Read/write via open and save panels",
                        granted: true
                    )
                }
                
                Text("These permissions are declared in the app's entitlements and are always enabled.")
                    .font(.caption)
                    .foregroundColor(.ttTextSecondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
    
    // MARK: - Helpers
    
    private func permissionIcon(granted: Bool) -> some View {
        Image(systemName: granted ? "checkmark.circle.fill" : "questionmark.circle.fill")
            .foregroundColor(granted ? .ttSuccess : .ttWarning)
            .font(.ttIcon(TTIcon.xxxl))
            .frame(width: 20)
    }
    
    private func permissionRow(icon: String, title: String, description: String, granted: Bool) -> some View {
        HStack(spacing: TTSpacing.sm) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(granted ? .ttSuccess : .ttError)
                .font(.ttIcon(TTIcon.xl))
            
            VStack(alignment: .leading, spacing: TTSpacing.hairline) {
                Text(title)
                    .font(.callout)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.ttTextSecondary)
            }
        }
    }
    
    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
