//
//  PairingSheet.swift
//  TTBDebugPlus — D2 (AC-8, AC-27, AC-31; 7-DESIGN-AUDIT §3.3): pair over Wi-Fi / relay with a QR.
//
//  The secret only ever lives in the QR on this screen: the iPhone reads it with its camera,
//  nothing sends it over the network. Phases come from `PairingSession`:
//  waiting (countdown) → handshaking → paired (closes after 1 s) · failed ("Try again") ·
//  expired after 5 min ("Refresh code"). Every spinner here has a reason next to it (AC-31).
//

import AppKit
import SwiftUI

struct PairingSheet: View {
    let connection: ConnectionViewModel

    static let qrSide: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpacing.md) {
            header
            if let session = connection.pairing {
                HStack(alignment: .top, spacing: TTSpacing.lg) {
                    qr(session)
                    VStack(alignment: .leading, spacing: TTSpacing.sm) {
                        steps
                        Spacer(minLength: 0)
                        status(session)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            footer
        }
        .padding(TTSpacing.lg)
        .frame(width: 560)
        .background(Color.ttBackground)
        .task(id: pairedId) {
            guard pairedId != nil else { return }
            try? await Task.sleep(for: .seconds(PairingSession.closeDelay))
            if !Task.isCancelled { connection.cancelPairing() }
        }
    }

    private var pairedId: UUID? {
        if case .paired(let id, _)? = connection.pairing?.phase { return id }
        return nil
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xxs) {
            Text("Pair with QR")
                .font(TTFont.heading3)
                .foregroundColor(.ttTextPrimary)
            Text("Debug this iPhone over Wi-Fi or the relay, without a cable.")
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextSecondary)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xs) {
            step(1, "Open the app on the iPhone and open the Debug Bridge screen (DebugBridgeViewController).")
            step(2, "Tap “Scan QR to pair over Wi-Fi…”.")
            step(3, "Point the camera at this code.")
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TTSpacing.xs) {
            Text("\(n)")
                .font(TTFont.badge)
                .foregroundColor(.ttTextSecondary)
                .frame(width: TTSpacing.md)
            Text(text)
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: QR

    private func qr(_ session: PairingSession) -> some View {
        let dimmed = session.phase == .expired
        return ZStack {
            RoundedRectangle(cornerRadius: TTRadius.lg)
                .fill(Color.white)
            if let image = QRCodeEngine.generate(payload: session.uri.uri, correction: .medium,
                                                 foreground: .black, background: .white,
                                                 size: Self.qrSide * 2) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .padding(TTSpacing.sm)
                    .opacity(dimmed ? 0.15 : 1)
            }
            if dimmed {
                Label("Code expired", systemImage: "clock.badge.xmark")
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
            }
        }
        .frame(width: Self.qrSide, height: Self.qrSide)
        .overlay(RoundedRectangle(cornerRadius: TTRadius.lg).stroke(Color.ttBorder, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dimmed ? "Pairing code, expired" : "Pairing code for \(session.uri.macName)")
        .accessibilityAddTraits(.isImage)
    }

    // MARK: Phase

    @ViewBuilder
    private func status(_ session: PairingSession) -> some View {
        switch session.phase {
        case .waiting:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: TTSpacing.xs) {
                    ProgressView().controlSize(.mini)
                    Text("Waiting for the iPhone to scan · expires in \(PairingSession.countdown(session.remaining(now: context.date)))")
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                        .monospacedDigit()
                }
            }
        case .handshaking(let name):
            HStack(spacing: TTSpacing.xs) {
                ProgressView().controlSize(.mini)
                Text("Connecting to \(name)…")
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
            }
        case .paired(_, let name):
            TTBanner(kind: .success, message: "Paired with \(name)")
        case .failed(let message):
            TTBanner(kind: .error, message: message,
                     trailing: AnyView(Button("Try again") { connection.refreshPairing() }
                        .buttonStyle(.ttSecondary).controlSize(.small)))
        case .expired:
            TTBanner(kind: .warning, message: "This code has expired. Make a new one to keep pairing.",
                     trailing: AnyView(Button("Refresh code") { connection.refreshPairing() }
                        .buttonStyle(.ttSecondary).controlSize(.small)))
        }
    }

    private var footer: some View {
        HStack {
            Label("The code stays on this screen; it is never sent over the network.", systemImage: "lock")
                .font(TTFont.labelSmall)
                .foregroundColor(.ttTextTertiary)
            Spacer()
            Button(pairedId == nil ? "Cancel" : "Done") { connection.cancelPairing() }
                .buttonStyle(.ttSecondary)
                .keyboardShortcut(.cancelAction)
        }
    }
}

extension View {
    /// Shows `PairingSheet` while a QR is up; closing it cancels the code.
    func pairingSheet(_ connection: ConnectionViewModel) -> some View {
        sheet(isPresented: Binding(
            get: { connection.pairing != nil },
            set: { if !$0 { connection.cancelPairing() } }
        )) {
            PairingSheet(connection: connection)
        }
    }
}
