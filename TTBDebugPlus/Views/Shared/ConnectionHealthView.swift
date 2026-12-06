//
//  ConnectionHealthView.swift
//  TTBDebugPlus — D2 (AC-8, AC-27, AC-31; 7-DESIGN-AUDIT §3.4): every device, every path, why.
//
//  Reads only `ConnectionViewModel`. Banners come from `HealthBanner` (most urgent first);
//  a device card shows its state, the paths it is seen on, pairing, and what to do next:
//  Retry when disconnected, Pair with QR… when it needs pairing, Unpair when paired.
//  A dial that spins for 30 s shows what to check instead of spinning on (AC-31).
//

import SwiftUI

struct ConnectionHealthView: View {
    @Environment(ConnectionViewModel.self) private var connection
    @State private var showsTrustHelp = false
    @State private var confirmUnpair: DevicePickerRow?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpacing.md) {
                header
                ForEach(connection.banners, id: \.self) { banner($0) }
                if connection.rows.isEmpty {
                    EmptyStateView(
                        icon: "iphone.slash",
                        title: "No device yet",
                        subtitle: "Plug in the cable and tap Trust, or run the app on a Simulator. "
                            + "For Wi-Fi or the relay, pair once with a QR code.",
                        actionTitle: "Pair with QR…",
                        action: { connection.startPairing() })
                } else {
                    ForEach(connection.rows) { row in
                        DeviceHealthCard(
                            row: row,
                            snapshots: connection.snapshots(of: row.id),
                            isSelected: row.id == connection.selectedDeviceId,
                            connection: connection,
                            onUnpair: { confirmUnpair = row })
                    }
                }
            }
            .padding(TTSpacing.lg)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.ttBackground)
        .onAppear { connection.pickerOpened() }
        .confirmationDialog(
            "Unpair \(confirmUnpair?.name ?? "this device")?",
            isPresented: Binding(get: { confirmUnpair != nil }, set: { if !$0 { confirmUnpair = nil } }),
            presenting: confirmUnpair
        ) { row in
            Button("Unpair", role: .destructive) { connection.forget(row.id) }
        } message: { _ in
            Text("This Mac forgets the device. Wi-Fi and relay need a new QR; USB pairs again on its own.")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: TTSpacing.xxs) {
                Text("Connection Health")
                    .font(TTFont.heading3)
                    .foregroundColor(.ttTextPrimary)
                Text("USB first, then Simulator, Wi-Fi and the relay. One row per device.")
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
            }
            Spacer()
            // With no rows, the empty state already offers "Pair with QR…".
            if !connection.rows.isEmpty {
                Button("Pair with QR…") { connection.startPairing() }
                    .buttonStyle(.ttSecondary)
            }
        }
    }

    @ViewBuilder
    private func banner(_ banner: HealthBanner) -> some View {
        switch banner {
        case .untrustedUSB:
            TTBanner(kind: .warning, message: "iPhone isn't trusting this Mac yet",
                     trailing: AnyView(
                        Button("How to trust") { showsTrustHelp.toggle() }
                            .buttonStyle(.link)
                            .popover(isPresented: $showsTrustHelp, arrowEdge: .bottom) { trustHelp }))
        case .needsPairing:
            TTBanner(kind: .info, message: "This device needs pairing before Wi-Fi debugging",
                     trailing: AnyView(
                        Button("Pair with QR…") { connection.startPairing() }
                            .buttonStyle(.ttSecondary).controlSize(.small)))
        case .clockSkew(let id):
            TTBanner(kind: .warning,
                     message: "Device clock is off by more than 60 s"
                        + (connection.rows.first { $0.id == id }.map { " (\($0.name))" } ?? ""))
        }
    }

    private var trustHelp: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xs) {
            Text("Trust this Mac")
                .font(TTFont.labelLarge)
            Text("1. Unlock the iPhone.\n2. Tap Trust on the “Trust This Computer?” alert and enter the passcode.\n"
                 + "3. No alert? Unplug and plug the cable back in.")
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(TTSpacing.md)
        .frame(width: 300, alignment: .leading)
    }
}

// MARK: - Device card

private struct DeviceHealthCard: View {
    let row: DevicePickerRow
    let snapshots: [DeviceDirectory.Snapshot]
    let isSelected: Bool
    let connection: ConnectionViewModel
    var onUnpair: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppState.self) private var appState

    private var ack: Wire.HelloAck? { snapshots.lazy.compactMap(\.helloAck).first }

    var body: some View {
        CardView(title: row.name, titleTrailing: AnyView(state)) {
            VStack(alignment: .leading, spacing: TTSpacing.sm) {
                details
                paths
                stalled
                actions
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: TTRadius.lg)
                .stroke(isSelected ? Color.ttPrimary : Color.clear, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(row.name), \(row.needsPairing ? "needs pairing" : row.chip.accessibilityValue)")
    }

    private var state: some View {
        HStack(spacing: TTSpacing.xxs) {
            if row.paired {
                TTSemanticChip(kind: .success, icon: "lock.fill", label: "Paired")
            }
            if row.needsPairing {
                TTSemanticChip(kind: .info, icon: "qrcode", label: "Needs pairing")
            } else {
                TTStatusPill(text: row.chip.title,
                             kind: ConnectionStatusChip.bannerKind(row.chip.tone),
                             showsDot: row.chip.glyph == .dot,
                             icon: reduceMotion && row.chip.glyph == .spinner
                                 ? ConnectionChipModel.reducedMotionReconnectSymbol : nil,
                             showsSpinner: row.chip.glyph == .spinner && !reduceMotion)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
            if let since = row.chip.countsFrom {
                TimelineView(ConnectionStatusChip.CountSchedule(since: since)) { _ in
                    detailText(row.chip.at(now: DeviceLink.uptime()).detail)
                }
            } else {
                detailText(row.chip.detail)
            }
            if let ack {
                Text("\(ack.model) · iOS \(ack.osVersion)\(ack.isSimulator ? " · Simulator" : "")")
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
                Text("\(ack.appInfo.bundleId) \(ack.appInfo.version) (\(ack.appInfo.build))")
                    .font(TTFont.codeSmall)
                    .foregroundColor(.ttTextTertiary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func detailText(_ detail: String?) -> some View {
        if let detail {
            Text(detail)
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextSecondary)
        }
    }

    private var paths: some View {
        HStack(spacing: TTSpacing.xxs) {
            Text("Seen on")
                .font(TTFont.labelSmall)
                .foregroundColor(.ttTextTertiary)
            ForEach(row.paths, id: \.self) { path in
                ChannelChip(channel: ConnectionChannel(path: path), style: .compact)
                    .opacity(path == row.path ? 1 : 0.6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seen on " + row.paths.map(\.displayTitle).joined(separator: ", "))
    }

    /// AC-31: once a dial has spun 30 s, say what to check.
    @ViewBuilder
    private var stalled: some View {
        if !row.needsPairing, ConnectingClock.spins(row.chip) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let waited = connection.waited(row.id) {
                    VStack(alignment: .leading, spacing: TTSpacing.xxs) {
                        Text("Trying for \(Int(waited)) s")
                            .font(TTFont.labelSmall)
                            .foregroundColor(.ttTextTertiary)
                            .monospacedDigit()
                        if let hint = ConnectingClock.hint(path: row.path, waited: waited) {
                            TTBanner(kind: .warning, message: hint,
                                     trailing: AnyView(Button("Retry") { connection.retry(row.id) }
                                        .buttonStyle(.ttSecondary).controlSize(.small)))
                        }
                    }
                }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: TTSpacing.xs) {
            if !isSelected, !row.needsPairing {
                Button("Show this device") {
                    connection.selectedDeviceId = row.id
                    appState.selectedTab = .device
                }
                    .buttonStyle(.ttSecondary)
            }
            if row.needsPairing {
                Button("Pair with QR…") { connection.startPairing() }
                    .buttonStyle(.ttPrimary)
            } else if row.chip.kind == .disconnected {
                Button("Retry") { connection.retry(row.id) }
                    .buttonStyle(.ttPrimary)
            }
            Spacer()
            if row.paired {
                Button("Unpair…", role: .destructive, action: onUnpair)
                    .buttonStyle(.ttSecondary)
            }
        }
        .controlSize(.small)
    }
}
