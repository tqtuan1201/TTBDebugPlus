//
//  DevicePickerView.swift
//  TTBDebugPlus — D1 (AC-29, 7-DESIGN-AUDIT §3.2): one row per device, whatever paths it is on.
//
//  Rows come from `DevicePickerModel` (merged by deviceId, USB > Simulator > LAN > Relay).
//  ⌃⌘1…9 picks a row: plain ⌘1…7 already switch tabs.
//

import SwiftUI

struct DevicePickerView: View {
    @Bindable var connection: ConnectionViewModel
    /// "Pair with QR…" / "Pair…": opens `PairingSheet` (D2).
    var onPair: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xs) {
            header
            if connection.untrustedUSBCount > 0 {
                TTBanner(kind: .warning, message: "Unlock the iPhone and tap Trust")
            }
            if connection.rows.isEmpty {
                emptyState
            } else {
                ForEach(connection.rows) { row in
                    DevicePickerRowView(
                        row: row,
                        waited: { connection.waited(row.id) },
                        isSelected: row.id == connection.selectedDeviceId,
                        dimmed: connection.untrustedUSBCount > 0 && row.path == .usb && row.chip.kind != .live,
                        onSelect: { connection.selectedDeviceId = row.id },
                        onPair: onPair
                    )
                }
            }
        }
        .background(shortcuts)
        .onAppear { connection.pickerOpened() }
    }

    private var header: some View {
        HStack {
            Text("DEVICES")
                .font(TTFont.sidebarHeader)
                .foregroundColor(.ttTextTertiary)
                .tracking(0.8)
            Spacer()
            Text("\(connection.rows.count)")
                .font(TTFont.badge)
                .foregroundColor(.ttTextSecondary)
                .accessibilityLabel("\(connection.rows.count) devices")
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xs) {
            Label("No device yet", systemImage: "iphone.slash")
                .font(TTFont.labelLarge)
                .foregroundColor(.ttTextPrimary)
            hint("cable.connector", "Plug in the cable and tap Trust")
            hint("macbook.and.iphone", "Run the app on a Simulator")
            Button("Pair with QR…") { onPair?() }
                .buttonStyle(.link)
                .font(TTFont.bodySmall)
                .disabled(onPair == nil)
        }
        .padding(TTSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: TTRadius.md).fill(Color.ttSurface))
        .accessibilityElement(children: .contain)
    }

    private func hint(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon)
            .font(TTFont.bodySmall)
            .foregroundColor(.ttTextSecondary)
    }

    /// Hidden buttons that own ⌃⌘1…9.
    private var shortcuts: some View {
        ZStack {
            ForEach(1 ... DevicePickerModel.shortcutCount, id: \.self) { n in
                Button("") { connection.select(shortcut: n) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.command, .control])
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 0, height: 0)
    }
}

struct DevicePickerRowView: View {
    let row: DevicePickerRow
    /// AC-31: seconds this row has spun; nil when it does not.
    var waited: (() -> TimeInterval?)? = nil
    let isSelected: Bool
    var dimmed: Bool = false
    var onSelect: () -> Void
    var onPair: (() -> Void)?

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: TTSpacing.sm) {
                Circle()
                    .fill(Color.forDevice(row.id.uuidString))
                    .frame(width: TTSpacing.sm, height: TTSpacing.sm)
                VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                    Text(row.name)
                        .font(TTFont.sidebarItem)
                        .foregroundColor(.ttTextPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: TTSpacing.xxs) {
                        if let os = row.osText {
                            Text(os)
                                .font(TTFont.badge)
                                .foregroundColor(.ttTextTertiary)
                        }
                        if let path = row.path {
                            ChannelChip(channel: ConnectionChannel(path: path), style: .compact)
                        }
                        if let udid = row.simUDID {
                            Text(udid)
                                .font(TTFont.badge)
                                .foregroundColor(.ttTextTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(udid)
                        }
                    }
                }
                Spacer(minLength: TTSpacing.xxs)
                trailing
            }
            .padding(.horizontal, TTSpacing.sm)
            .padding(.vertical, TTSpacing.xs)
            .frame(minHeight: TTSpacing.controlHit)
            .background(
                RoundedRectangle(cornerRadius: TTRadius.md)
                    .fill(isSelected ? Color.ttPrimary.opacity(TTOpacity.medium) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.5 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private var trailing: some View {
        if row.needsPairing {
            Button("Pair…") { onPair?() }
                .buttonStyle(.ttSecondary)
                .controlSize(.small)
                .disabled(onPair == nil)
        } else {
            VStack(alignment: .trailing, spacing: TTSpacing.xxxs) {
                if let waited, ConnectingClock.spins(row.chip) {
                    // AC-31: a row that spins 30 s says why; the clock runs only while it spins.
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        status(row.chip.stalled(path: row.path, waited: waited()))
                    }
                } else {
                    status(row.chip)
                }
                if let n = row.shortcut {
                    Text("⌃⌘\(n)")
                        .font(TTFont.badge)
                        .foregroundColor(.ttTextTertiary)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    /// The state pill plus, when there is one, the reason under it (AC-31: a failed or stalled
    /// row says why in the picker too, not only in Connection Health).
    private func status(_ chip: ConnectionChipModel) -> some View {
        VStack(alignment: .trailing, spacing: TTSpacing.xxxs) {
            TTStatusPill(text: chip.title,
                         kind: ConnectionStatusChip.bannerKind(chip.tone),
                         showsDot: true)
            if chip.kind == .disconnected || chip.reason != nil, let detail = chip.detail {
                Text(detail)
                    .font(TTFont.badge)
                    .foregroundColor(chip.tone == .error ? .ttError : .ttWarning)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .help(chip.reason ?? chip.text)
    }

    private var accessibilityText: String {
        var parts = [row.name]
        if let os = row.osText { parts.append(os) }
        if let path = row.path { parts.append(path.displayTitle) }
        if let udid = row.simUDID { parts.append("UDID \(udid)") }
        parts.append(row.needsPairing ? "needs pairing" : row.chip.accessibilityValue)
        return parts.joined(separator: ", ")
    }
}
