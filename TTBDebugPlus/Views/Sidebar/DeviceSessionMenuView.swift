//
//  DeviceSessionMenuView.swift
//  TTBDebugPlus — D2 (AC-8, AC-27, AC-31): the device popover in the sidebar and the menu bar.
//
//  One row per device from `ConnectionViewModel` (same rows as the picker): show it, pair it
//  with a QR, retry it, unpair it. "Clear Logs" still clears the legacy log store until D3
//  moves logs onto `LogStore`.
//

import AppKit
import SwiftUI

// MARK: - Button

struct DeviceSessionMenuButton: View {
    @Environment(ConnectionViewModel.self) private var connection
    @Environment(DeviceDataStore.self) private var dataStore
    @Environment(\.openWindow) private var openWindow
    @State private var showPopover = false
    var showsLabel = false
    /// In the menu bar the pairing sheet lives in the main window: bring it up first.
    var opensMainWindowToPair = false

    private var liveCount: Int { connection.rows.filter { $0.chip.kind == .live }.count }

    var body: some View {
        Button(action: { showPopover.toggle() }) {
            Group {
                if showsLabel {
                    Label("Devices", systemImage: AppIcon.deviceSessions)
                } else {
                    Image(systemName: AppIcon.deviceSessions)
                }
            }
            .font(TTFont.labelSmall)
            .foregroundColor(liveCount > 0 ? .ttSuccess : .ttTextTertiary)
            .frame(
                minWidth: showsLabel ? 0 : TTSpacing.controlHit,
                maxWidth: showsLabel ? .infinity : TTSpacing.controlHit,
                minHeight: showsLabel ? TTSpacing.accessibleControlHit : TTSpacing.controlHit,
                maxHeight: showsLabel ? TTSpacing.accessibleControlHit : TTSpacing.controlHit
            )
            .background(
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .fill(Color.ttSurface.opacity(showPopover ? 0.9 : 1.0))
                    .overlay(
                        RoundedRectangle(cornerRadius: TTRadius.sm)
                            .stroke(Color.ttBorder.opacity(0.5), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .help(connection.rows.isEmpty ? "Devices" : "Devices (\(liveCount) live of \(connection.rows.count))")
        .accessibilityLabel("Devices")
        .accessibilityValue("\(liveCount) live of \(connection.rows.count)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            DeviceSessionMenuView(connection: connection, onPair: pair, onClearLogs: {
                dataStore.clearAllLogs()
            })
        }
    }

    private func pair() {
        showPopover = false
        if opensMainWindowToPair {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main-window")
        }
        connection.startPairing()
    }
}

// MARK: - Popover

struct DeviceSessionMenuView: View {
    let connection: ConnectionViewModel
    var onPair: () -> Void
    var onClearLogs: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: TTSpacing.sm) {
                Image(systemName: AppIcon.deviceSessions)
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextSecondary)
                Text("Devices")
                    .font(TTFont.heading3)
                    .foregroundColor(.ttTextPrimary)
                Spacer()
                if let onClearLogs, !connection.rows.isEmpty {
                    Button(action: onClearLogs) {
                        Label("Clear Logs", systemImage: "trash")
                            .font(TTFont.labelSmall)
                            .foregroundColor(.ttError)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(TTSpacing.md)

            Divider()

            if connection.untrustedUSBCount > 0 {
                TTBanner(kind: .warning, message: "iPhone isn't trusting this Mac yet — unlock it and tap Trust")
                    .padding([.horizontal, .top], TTSpacing.sm)
            }

            if connection.rows.isEmpty {
                VStack(alignment: .leading, spacing: TTSpacing.xs) {
                    Label("No device yet", systemImage: "iphone.slash")
                        .font(TTFont.labelLarge)
                        .foregroundColor(.ttTextPrimary)
                    Text("Plug in the cable, run the app on a Simulator, or pair over Wi-Fi.")
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                }
                .padding(TTSpacing.md)
            } else {
                ScrollView {
                    VStack(spacing: TTSpacing.xxs) {
                        ForEach(connection.rows) { row in
                            DeviceMenuRow(row: row,
                                          isSelected: row.id == connection.selectedDeviceId,
                                          connection: connection,
                                          onPair: onPair)
                        }
                    }
                    .padding(TTSpacing.xs)
                }
                .frame(maxHeight: 380)
            }

            Divider()

            HStack {
                Button("Pair with QR…", action: onPair)
                    .buttonStyle(.ttSecondary)
                    .controlSize(.small)
                Spacer()
            }
            .padding(TTSpacing.sm)
        }
        .frame(width: 360)
        .background(Color.ttSurface)
        .onAppear { connection.pickerOpened() }
    }
}

// MARK: - Row

private struct DeviceMenuRow: View {
    let row: DevicePickerRow
    let isSelected: Bool
    let connection: ConnectionViewModel
    var onPair: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: TTSpacing.sm) {
            DevicePickerRowView(row: row, isSelected: isSelected,
                                onSelect: { if !row.needsPairing { connection.selectedDeviceId = row.id } },
                                onPair: onPair)
            Menu {
                if !row.needsPairing, !isSelected {
                    Button("Show this device") { connection.selectedDeviceId = row.id }
                }
                if row.chip.kind == .disconnected, !row.needsPairing {
                    Button("Retry") { connection.retry(row.id) }
                }
                if row.paired {
                    Divider()
                    Button("Unpair", role: .destructive) { connection.forget(row.id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .opacity(isHovered || isSelected ? 1 : 0.4)
            .accessibilityLabel("Actions for \(row.name)")
        }
        .onHover { isHovered = $0 }
    }
}
