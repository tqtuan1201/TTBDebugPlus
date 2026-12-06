//
//  TutorialGuideView.swift
//  DebugKit
//
//  Phase 9 — beginner-friendly "how to connect" walkthrough, placed before Integration
//  Guide in the tab order. Distinct scope from Integration Guide on purpose: this is about
//  the CONNECTION mechanics (pairing an already-integrated app), not writing code — see
//  plans/2026-07-13-connection-reliability/phase-09-connection-help-ux-redesign.md Part 4.
//

import SwiftUI

struct TutorialGuideView: View {
    @State private var selectedMethod: TutorialMethod? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                prerequisiteBanner
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxl)

                methodPicker
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxl)

                if let method = selectedMethod {
                    walkthrough(for: method)
                        .padding(.horizontal, TTSpacing.xxxl)
                        .padding(.bottom, TTSpacing.xxl)
                        .transition(.opacity)
                }

                verificationSection
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxl)

                commonIssuesSection
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxxxl)
            }
        }
        .background(Color.ttBackground)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: TTSpacing.inputPaddingH) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.ttPrimary.opacity(0.12))
                    .frame(width: 40, height: 40)
                Image(systemName: "hand.wave.fill")
                    .font(.ttIcon(TTIcon.xxl))
                    .foregroundColor(.ttPrimary)
            }
            VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                Text("Connect Your iPhone")
                    .font(TTFont.displayMedium)
                    .foregroundColor(.ttTextPrimary)
                Text("Step by step — no code, no reading required")
                    .font(TTFont.bodyMedium)
                    .foregroundColor(.ttTextSecondary)
            }
        }
        .padding(.horizontal, TTSpacing.xxxl)
        .padding(.top, TTSpacing.xxl)
        .padding(.bottom, TTSpacing.xl)
    }

    private var prerequisiteBanner: some View {
        TTBanner(
            kind: .info,
            message: "This assumes your iOS app already has the SDK added and TTDebugBridge.start() is called. Not done yet? See the Integration Guide tab first.",
            title: "Before you start"
        )
    }

    // MARK: - Method Picker

    private var methodPicker: some View {
        VStack(alignment: .leading, spacing: TTSpacing.md) {
            Text("CHOOSE HOW TO CONNECT")
                .font(TTFont.sidebarHeader)
                .foregroundColor(.ttTextSecondary)
                .tracking(1.2)

            HStack(spacing: TTSpacing.lg) {
                methodCard(
                    method: .wifi,
                    icon: "antenna.radiowaves.left.and.right",
                    tint: .ttChannelLanForeground,
                    title: "Wi-Fi",
                    subtitle: "Same Wi-Fi — pair with a QR once"
                )
                methodCard(
                    method: .relay,
                    icon: "globe",
                    tint: .ttChannelRelayForeground,
                    title: "Relay",
                    subtitle: "Any network — through your relay server"
                )
            }
        }
    }

    private func methodCard(method: TutorialMethod, icon: String, tint: Color, title: String, subtitle: String) -> some View {
        let isSelected = selectedMethod == method
        return Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                selectedMethod = isSelected ? nil : method
            }
        }) {
            VStack(spacing: TTSpacing.inputPaddingH) {
                Image(systemName: icon)
                    .font(TTFont.lightDisplay(base: 32))
                    .foregroundColor(tint)
                Text(title)
                    .font(TTFont.heading3)
                    .foregroundColor(.ttTextPrimary)
                Text(subtitle)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextTertiary)
                    .multilineTextAlignment(.center)
                Image(systemName: isSelected ? "chevron.up" : "chevron.down")
                    .font(TTFont.labelMedium)
                    .foregroundColor(.ttTextTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, TTSpacing.xl)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isSelected ? tint.opacity(0.1) : Color.ttSurface.opacity(0.75))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(isSelected ? tint : Color.ttBorder.opacity(0.5), lineWidth: isSelected ? 2 : 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Walkthrough

    @ViewBuilder
    private func walkthrough(for method: TutorialMethod) -> some View {
        CardView(title: method == .wifi ? "WI-FI — 3 STEPS" : "RELAY — 3 STEPS") {
            let methodSteps = steps(for: method)
            VStack(alignment: .leading, spacing: TTSpacing.lg) {
                ForEach(Array(methodSteps.enumerated()), id: \.offset) { index, step in
                    tutorialStepRow(number: index + 1, step: step)
                    if index < methodSteps.count - 1 {
                        Divider().background(Color.ttBorder.opacity(0.3))
                    }
                }
            }
        }
    }

    private func tutorialStepRow(number: Int, step: TutorialStep) -> some View {
        HStack(alignment: .top, spacing: TTSpacing.chromeInsetH) {
            ZStack {
                Circle()
                    .fill(Color.ttPrimary)
                    .frame(width: 26, height: 26)
                Text("\(number)")
                    .font(TTFont.codeMedium)
                    .foregroundColor(.ttTextOnAccent)
            }
            VStack(alignment: .leading, spacing: TTSpacing.xxs) {
                Text(step.title)
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
                Text(step.detail)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
            }
            Spacer()
            Image(systemName: step.icon)
                .font(TTFont.heading2)
                .foregroundColor(.ttTextTertiary)
        }
    }

    // MARK: - Verification

    private var verificationSection: some View {
        CardView(title: "HOW TO KNOW IT WORKED") {
            VStack(alignment: .leading, spacing: TTSpacing.inputPaddingH) {
                Text("Your device shows up in the sidebar with a green dot and a channel badge:")
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
                HStack(spacing: TTSpacing.sm) {
                    ChannelChip(channel: .usb, style: .compact)
                    ChannelChip(channel: .simulator, style: .compact)
                    ChannelChip(channel: .lan, style: .compact)
                    ChannelChip(channel: .relay(isRemoteView: false), style: .compact)
                }
                Text("The badge tells you which path it's using. With several paths, DebugKit picks USB, then Simulator, then Wi-Fi, then Relay.")
                    .font(TTFont.labelSmall)
                    .foregroundColor(.ttTextTertiary)
            }
        }
    }

    // MARK: - Common Issues

    private var commonIssuesSection: some View {
        VStack(alignment: .leading, spacing: TTSpacing.md) {
            Text("COMMON ISSUES")
                .font(TTFont.sidebarHeader)
                .foregroundColor(.ttTextSecondary)
                .tracking(1.2)

            TTBanner(
                kind: .error,
                message: "Missing Info.plist keys on iOS — this is a code setup issue, not a pairing one. See Integration Guide → Step 2.",
                title: "Xcode console shows \"NoAuth -65555\""
            )
            TTBanner(
                kind: .warning,
                message: "USB and Simulator need nothing — check the app called TTDebugBridge.start() in a DEBUG build. On Wi-Fi, check both devices share the same network and the device is paired (Connection Health → Pair with QR…).",
                title: "Device never appears"
            )
            TTBanner(
                kind: .warning,
                message: "On iPhone: Settings → Privacy & Security → Local Network → enable for this app, then reopen the app. USB still works without it.",
                title: "iOS asked for \"Local Network\" access and you tapped Don't Allow"
            )
        }
    }

    // MARK: - Step Data

    private func steps(for method: TutorialMethod) -> [TutorialStep] {
        switch method {
        case .wifi:
            return [
                TutorialStep(
                    title: "Same Wi-Fi",
                    detail: "Connect your iPhone and this Mac to the same Wi-Fi network. (USB and Simulator need no setup at all — they show up on their own.)",
                    icon: "wifi"
                ),
                TutorialStep(
                    title: "Pair once with a QR",
                    detail: "On the Mac choose Pair with QR… (device menu or Connection Health). On the iPhone open the Debug Bridge screen → “Scan QR to pair over Wi-Fi…” and point the camera at the code. Codes expire after 5 minutes.",
                    icon: "qrcode.viewfinder"
                ),
                TutorialStep(
                    title: "Done — remembered",
                    detail: "From now on the Mac reconnects to this device on Wi-Fi by itself. Unpair any time from Connection Health.",
                    icon: "checkmark.circle"
                )
            ]
        case .relay:
            return [
                TutorialStep(
                    title: "Set the relay URL",
                    detail: "In DebugKit: Settings → Relay, enter your relay server (or host it from this Mac). The relay only forwards bytes — it cannot read or forge a session.",
                    icon: "arrow.triangle.2.circlepath"
                ),
                TutorialStep(
                    title: "Pair with QR",
                    detail: "Pair with QR… now carries the relay URL. Scan it from the Debug Bridge screen on the iPhone — the same pairing as Wi-Fi.",
                    icon: "qrcode.viewfinder"
                ),
                TutorialStep(
                    title: "Done — any network",
                    detail: "When USB, Simulator and Wi-Fi are not reachable, the Mac dials the device through the relay automatically.",
                    icon: "checkmark.seal"
                )
            ]
        }
    }
}

// MARK: - Model

enum TutorialMethod: Equatable {
    case wifi
    case relay
}

struct TutorialStep {
    let title: String
    let detail: String
    let icon: String
}

#Preview {
    TutorialGuideView()
        .frame(width: 900, height: 900)
        .preferredColorScheme(.dark)
}
