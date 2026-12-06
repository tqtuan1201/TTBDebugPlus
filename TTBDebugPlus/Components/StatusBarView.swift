//
//  StatusBarView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Bottom status bar — increased height, conditional metrics
//  2026-07-15: Phase 2 — spacing/typography tokens.
//

import SwiftUI

struct StatusBarView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore

    private var hasDevice: Bool {
        dataStore.selectedDevice?.isOnline == true
    }

    /// USB / Simulator / paired LAN are always listened for (AC-2): no device is "waiting",
    /// not "off".
    private var serverStatusColor: Color {
        if dataStore.selectedDevice?.isLinkWarning == true { return .ttWarning }
        return dataStore.onlineDevices.isEmpty ? .ttTextTertiary : .ttSuccess
    }

    private var serverStatusText: String {
        dataStore.onlineDevices.isEmpty ? "WAITING" : "ONLINE"
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left side: Server status + device metrics
            HStack(spacing: TTSpacing.lg) {
                // Link status: any device online
                HStack(spacing: TTSpacing.xs) {
                    Circle()
                        .fill(serverStatusColor)
                        .frame(width: TTSpacing.xs, height: TTSpacing.xs)
                    Text(serverStatusText)
                        .font(TTFont.statusBar)
                        .foregroundColor(serverStatusColor)
                }

                // Only show metrics when a device is connected (no more "--" values)
                if hasDevice, let perf = dataStore.selectedDevice?.latestPerformance {
                    // Divider
                    Rectangle()
                        .fill(Color.ttBorder.opacity(0.4))
                        .frame(width: 1, height: TTIcon.xl)

                    // Memory
                    HStack(spacing: TTSpacing.tight) {
                        Image(systemName: "memorychip")
                            .font(.ttIcon(TTIcon.sm))
                            .foregroundColor(.ttTextTertiary)
                        Text(String(format: "%.0f MB", perf.memoryUsedMB))
                            .font(TTFont.statusBar)
                            .foregroundColor(.ttTextSecondary)
                    }

                    // CPU
                    HStack(spacing: TTSpacing.tight) {
                        Image(systemName: "cpu")
                            .font(.ttIcon(TTIcon.sm))
                            .foregroundColor(.ttTextTertiary)
                        Text(String(format: "%.1f%%", perf.cpuUsage))
                            .font(TTFont.statusBar)
                            .foregroundColor(perf.cpuUsage > 80 ? .ttWarning : .ttTextSecondary)
                    }
                }
            }
            .padding(.leading, TTSpacing.lg)

            Spacer()

            // Right side: Connection + events
            HStack(spacing: TTSpacing.md) {
                let totalEvents = dataStore.totalAPILogs + dataStore.totalConsoleLogs
                if totalEvents > 0 {
                    Text("\(totalEvents.formatted()) events")
                        .font(TTFont.statusBar)
                        .foregroundColor(.ttTextTertiary)

                    Rectangle()
                        .fill(Color.ttBorder.opacity(0.4))
                        .frame(width: 1, height: TTIcon.xl)
                }

                if let device = dataStore.selectedDevice,
                   device.isOnline {
                    HStack(spacing: TTSpacing.xs) {
                        ConnectionIndicator(isConnected: true)
                        Text(device.displayName)
                            .font(TTFont.statusBar)
                            .foregroundColor(.ttTextSecondary)
                    }
                } else if dataStore.onlineDevices.isEmpty {
                    ConnectionIndicator(isConnected: false, label: "No device")
                }
            }
            .padding(.trailing, TTSpacing.lg)
        }
        .frame(height: TTSpacing.statusBarHeight)
        .background(Color.ttBackground)
        .overlay(
            Rectangle()
                .fill(Color.ttBorder.opacity(0.3))
                .frame(height: 1),
            alignment: .top
        )
    }
}

#Preview {
    StatusBarView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .preferredColorScheme(.dark)
}
