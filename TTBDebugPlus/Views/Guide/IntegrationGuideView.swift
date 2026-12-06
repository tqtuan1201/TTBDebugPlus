//
//  IntegrationGuideView.swift
//  DebugKit
//
//  Created by TuanTruong on 2026-03-27.
//  iOS SDK setup guide with numbered steps and copyable code snippets
//

import SwiftUI

struct IntegrationGuideView: View {
    @Environment(DeviceDataStore.self) var dataStore
    @State private var expandedStep: Int? = 1
    @State private var copiedStep: Int? = nil
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Header
                header
                
                // Connection status
                connectionStatusBanner
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxl)
                
                // Steps
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { step in
                        StepView(
                            step: step,
                            isExpanded: expandedStep == step.number,
                            isCopied: copiedStep == step.number,
                            onToggle: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    expandedStep = expandedStep == step.number ? nil : step.number
                                }
                            },
                            onCopy: { copyCode(step) }
                        )
                    }
                }
                .padding(.horizontal, TTSpacing.xxxl)
                
                // Troubleshooting
                troubleshootingSection
                    .padding(.horizontal, TTSpacing.xxxl)
                    .padding(.top, TTSpacing.xxxl)
                    .padding(.bottom, TTSpacing.xxxxl)
            }
        }
        .background(Color.ttBackground)
    }
    
    // MARK: - Header
    private var header: some View {
        VStack(alignment: .leading, spacing: TTSpacing.sm) {
            HStack(spacing: TTSpacing.inputPaddingH) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.ttPrimary.opacity(0.12))
                        .frame(width: 40, height: 40)
                    Image(systemName: AppIcon.devTools)
                        .font(.ttIcon(TTIcon.xxl))
                        .foregroundColor(.ttPrimary)
                }
                
                VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                    Text("iOS SDK Integration")
                        .font(TTFont.displayMedium)
                        .foregroundColor(.ttTextPrimary)
                    Text("Set up your iOS app to send logs to TTBDebugPlus")
                        .font(TTFont.bodyMedium)
                        .foregroundColor(.ttTextSecondary)
                }
            }
        }
        .padding(.horizontal, TTSpacing.xxxl)
        .padding(.top, TTSpacing.xxl)
        .padding(.bottom, TTSpacing.xl)
    }
    
    // MARK: - Connection Status
    /// USB and Simulator are always open on the Mac (AC-2): nothing to start here. The banner
    /// only says whether an app is talking to the Mac right now.
    private var connectionStatusBanner: some View {
        let online = dataStore.onlineDevices
        let hasDevices = !online.isEmpty
        let paths = Set(online.map(\.connectionChannel.badgeLabel)).sorted().joined(separator: ", ")

        return HStack(spacing: TTSpacing.lg) {
            statusItem(
                icon: AppIcon.connectionHealth,
                title: "Listening",
                isOk: true,
                okText: "USB, Simulator and Wi-Fi (paired) — always on",
                failText: ""
            )

            Divider().frame(height: 40)

            statusItem(
                icon: AppIcon.device,
                title: "iOS App",
                isOk: hasDevices,
                okText: "\(online.count) online · \(paths)",
                failText: "Plug in a device or run the app in Simulator"
            )

            Spacer()
        }
        .padding(TTSpacing.lg)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(hasDevices ? TTBannerKind.success.background : TTBannerKind.warning.background)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(hasDevices
                                ? TTBannerKind.success.border.opacity(0.55)
                                : TTBannerKind.warning.border.opacity(0.55),
                                lineWidth: 1)
                )
        )
    }
    
    private func statusItem(icon: String, title: String, isOk: Bool, okText: String, failText: String) -> some View {
        let kind: TTBannerKind = isOk ? .success : .warning
        return HStack(spacing: TTSpacing.inputPaddingH) {
            ZStack {
                Circle()
                    .fill(kind.background)
                    .frame(width: 36, height: 36)
                    .overlay(Circle().stroke(kind.border.opacity(0.55), lineWidth: 1))
                Image(systemName: icon)
                    .font(.ttIcon(TTIcon.xxl))
                    .foregroundColor(kind.foreground)
            }
            
            VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                HStack(spacing: TTSpacing.xs) {
                    Text(title)
                        .font(TTFont.labelLarge)
                        .foregroundColor(.ttTextPrimary)
                    Image(systemName: isOk ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.ttIcon(TTIcon.lg))
                        .foregroundColor(kind.foreground)
                }
                Text(isOk ? okText : failText)
                    .font(TTFont.labelSmall)
                    .foregroundColor(kind.foreground)
            }
        }
    }
    
    // MARK: - Steps Data
    // NOTE: These 6 steps mirror the "iOS SDK Integration" section of TTBDebugPlus/source/README.md
    // and TTBaseUIKit/MIGRATION-3.0.md (DebugBridge 3.0). Keep them in sync when editing either one.
    private var steps: [IntegrationStep] {
        [
            IntegrationStep(
                number: 1,
                title: "Add TTBaseUIKit 3.0",
                description: "DebugBridge ships inside TTBaseUIKit (iOS 15+). Add the package with Swift Package Manager or CocoaPods.",
                code: """
                // Swift Package Manager — Package.swift:
                dependencies: [
                    .package(
                        url: "https://github.com/tqtuan1201/TTBaseUIKit.git",
                        from: "3.0.0"
                    )
                ]

                // CocoaPods — Podfile:
                pod 'TTBaseUIKit', '~> 3.0'
                """,
                language: "swift",
                note: "The bridge code lives in TTBaseUIKit/Support/DebugBridge/. Nothing to copy by hand."
            ),
            IntegrationStep(
                number: 2,
                title: "Start the bridge (USB + Simulator)",
                description: "One call at launch. USB and Simulator work with no Info.plist keys and no permission prompt. Wrap it in #if DEBUG.",
                code: """
                import TTBaseUIKit

                func application(
                    _ application: UIApplication,
                    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
                ) -> Bool {
                    #if DEBUG
                    TTDebugBridge.start()
                    #endif
                    return true
                }
                """,
                language: "swift",
                note: "Plug the iPhone into this Mac (or run in Simulator): it shows up in the sidebar within a second or two. TTBDebugPlus is always listening — there is no server to start."
            ),
            IntegrationStep(
                number: 3,
                title: "Send console and API logs",
                description: "Replace print() with TTBPrint(), or call TTDebugBridge.log. Send each HTTP exchange from your network layer with logAPI.",
                code: """
                // Console — prints to Xcode and sends to the Mac:
                TTBPrint("Profile loaded", level: .info, subsystem: "Network")
                TTDebugBridge.log("Cache miss", level: .warning, category: "Cache")

                // API — e.g. in your URLSession / Alamofire completion:
                TTDebugBridge.logAPI(.init(
                    method: request.httpMethod ?? "GET",
                    url: request.url?.absoluteString ?? "",
                    requestHeaders: request.allHTTPHeaderFields ?? [:],
                    requestBody: request.httpBody,
                    status: http.statusCode,
                    responseHeaders: http.allHeaderFields as? [String: String],
                    responseBody: data,
                    duration: elapsed
                ))
                """,
                language: "swift",
                note: "Records are kept on the device while no Mac is connected and sent when it comes back. Bodies over 256 KB are cut (Config.maxInlineBody)."
            ),
            IntegrationStep(
                number: 4,
                title: "Wi-Fi: Info.plist + QR pairing (optional)",
                description: "Only needed to connect without a cable. iOS asks for Local Network access only after the first Mac is paired.",
                code: """
                <!-- Info.plist (Wi-Fi only) -->
                <key>NSLocalNetworkUsageDescription</key>
                <string>Connects to TTBDebugPlus on your Mac to show debug logs.</string>
                <key>NSBonjourServices</key>
                <array>
                    <string>_ttbdebug._tcp</string>
                </array>
                <!-- Only if you show the built-in QR scanner -->
                <key>NSCameraUsageDescription</key>
                <string>Scans the TTBDebugPlus pairing code.</string>
                """,
                language: "xml",
                note: "Pair: on the Mac choose Pair with QR… (device menu or Connection Health). On the iPhone open DebugBridgeViewController() (or DebugBridgeStatusView) → Scan, or call TTDebugBridge.pair(fromQR:). Codes expire after 5 minutes."
            ),
            IntegrationStep(
                number: 5,
                title: "Remote: Relay URL (optional)",
                description: "For a device on another network. Run a relay (Settings → Relay → Host the relay on this Mac, or your own server) and set its URL before pairing — the QR carries it.",
                code: """
                // Usually nothing to write: the relay URL comes from the pairing QR.
                // To force one in code:
                #if DEBUG
                TTDebugBridge.start(.init(relay: URL(string: "wss://relay.example.com")))
                #endif

                // No Wi-Fi at all (USB/Simulator only, no Local Network prompt):
                TTDebugBridge.start(.init(lan: false))
                """,
                language: "swift",
                note: "Every message on every path is signed (HMAC) with the key made at pairing; the relay only forwards bytes."
            ),
            IntegrationStep(
                number: 6,
                title: "Watch the state (optional)",
                description: "The bridge reports where it is: idle → listening → live(peer). The Mac side shows the same as a chip per device.",
                code: """
                Task {
                    for await state in TTDebugBridge.states {
                        switch state {
                        case .listening(let port): print("[Debug] waiting on :\\(port)")
                        case .live(let peer):      print("[Debug] live with \\(peer.macName) via \\(peer.path)")
                        case .suspended:           print("[Debug] app in background")
                        case .failed(let f):       print("[Debug] failed: \\(f)")
                        case .idle:                break
                        }
                    }
                }
                """,
                language: "swift",
                note: "Dark / Light from the Mac's Device tab, screenshots and performance samples need no code: start() turns them on."
            ),
        ]
    }
    
    // MARK: - Troubleshooting

    /// Scoped to CODE/BUILD topics only (Phase 9) — connection-mechanics issues (NoAuth,
    /// device not appearing, permission denied, connection drops...) moved to the Tutorial
    /// Guide tab, which explains them with a beginner-friendly walkthrough instead of a raw
    /// error-log card. Keeping both here too would just be the duplication Phase 7 already
    /// spent effort removing elsewhere.
    private var troubleshootingSection: some View {
        CardView(title: "TROUBLESHOOTING (CODE & BUILD)") {
            VStack(alignment: .leading, spacing: TTSpacing.xl) {
                TTBanner(
                    kind: .info,
                    message: "Having trouble actually connecting (device not appearing, permission errors, etc.)? See the Tutorial Guide tab — this section only covers code/build topics."
                )

                Divider().background(Color.ttBorder.opacity(0.2))

                // Production safety
                troubleItem(
                    errorLog: "How to exclude from production builds?",
                    icon: "lock.shield.fill",
                    iconColor: .ttSuccess,
                    title: "Ensure it doesn't ship in release builds",
                    explanation: "The bridge does nothing until start() is called, and its screenshot / console hooks are compiled only in DEBUG. Still wrap your calls in #if DEBUG so Release builds carry none of it.",
                    solution: "Wrap all TTDebugBridge calls in:\n#if DEBUG\n    TTDebugBridge.start()\n#endif\n\nVerify by: Build for Release → search the binary for TTDebugBridge.start → should not exist."
                )
            }
        }
    }
    
    private func troubleItem(errorLog: String, icon: String, iconColor: Color, title: String, explanation: String, solution: String) -> some View {
        VStack(alignment: .leading, spacing: TTSpacing.inputPaddingH) {
            // Error log preview — high-contrast error surface
            HStack(spacing: TTSpacing.xs) {
                Image(systemName: "terminal.fill")
                    .font(.ttIcon(TTIcon.sm))
                    .foregroundColor(TTBannerKind.error.foreground)
                Text(errorLog)
                    .font(TTFont.codeMedium)
                    .foregroundColor(TTBannerKind.error.foreground)
                    .lineLimit(1)
            }
            .padding(.horizontal, TTSpacing.inputPaddingH)
            .padding(.vertical, TTSpacing.xs)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(TTBannerKind.error.background)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(TTBannerKind.error.border.opacity(0.55), lineWidth: 1)
                    )
            )
            
            // Title
            HStack(spacing: TTSpacing.sm) {
                Image(systemName: icon)
                    .font(.ttIcon(TTIcon.xl))
                    .foregroundColor(iconColor)
                Text(title)
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
            }
            
            // Explanation
            HStack(alignment: .top, spacing: TTSpacing.sm) {
                Image(systemName: "info.circle")
                    .font(.ttIcon(TTIcon.md))
                    .foregroundColor(.ttPrimary)
                    .padding(.top, TTSpacing.xxxs)
                Text(explanation)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
            }
            .padding(.leading, TTSpacing.xxs)
            
            // Solution
            HStack(alignment: .top, spacing: TTSpacing.sm) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.ttIcon(TTIcon.md))
                    .foregroundColor(TTBannerKind.success.foreground)
                    .padding(.top, TTSpacing.xxxs)
                VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                    Text("Solution:")
                        .font(TTFont.labelSmall)
                        .foregroundColor(TTBannerKind.success.foreground)
                    Text(solution)
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                }
            }
            .padding(TTSpacing.inputPaddingH)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TTBannerKind.success.background)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(TTBannerKind.success.border.opacity(0.55), lineWidth: 1)
                    )
            )
            .padding(.leading, TTSpacing.xxs)
        }
    }
    
    // MARK: - Copy Code
    private func copyCode(_ step: IntegrationStep) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(step.code, forType: .string)
        copiedStep = step.number
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if copiedStep == step.number { copiedStep = nil }
        }
    }
}

// MARK: - Step View
struct StepView: View {
    let step: IntegrationStep
    let isExpanded: Bool
    let isCopied: Bool
    var onToggle: () -> Void
    var onCopy: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Step header
            Button(action: onToggle) {
                HStack(spacing: TTSpacing.chromeInsetH) {
                    // Step number + connector line
                    VStack(spacing: 0) {
                        ZStack {
                            Circle()
                                .fill(isExpanded ? Color.ttPrimary : Color.ttSurface)
                                .frame(width: 32, height: 32)
                                .overlay(
                                    Circle()
                                        .stroke(isExpanded ? Color.clear : Color.ttBorder, lineWidth: 1)
                                )
                            Text("\(step.number)")
                                .font(TTFont.codeLarge)
                                .foregroundColor(isExpanded ? .white : .ttTextSecondary)
                        }
                    }
                    
                    VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                        Text(step.title)
                            .font(TTFont.heading3)
                            .foregroundColor(.ttTextPrimary)
                        Text(step.description)
                            .font(TTFont.bodySmall)
                            .foregroundColor(.ttTextTertiary)
                            .lineLimit(isExpanded ? nil : 1)
                    }
                    
                    Spacer()
                    
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.ttIcon(TTIcon.lg))
                        .foregroundColor(.ttTextTertiary)
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, TTSpacing.chromeInsetH)
            
            // Expanded content
            if isExpanded {
                VStack(alignment: .leading, spacing: TTSpacing.md) {
                    // Code block
                    VStack(alignment: .leading, spacing: 0) {
                        // Code header
                        HStack {
                            HStack(spacing: TTSpacing.xs) {
                                Circle().fill(Color.ttError.opacity(0.8)).frame(width: 8, height: 8)
                                Circle().fill(Color.ttWarning.opacity(0.8)).frame(width: 8, height: 8)
                                Circle().fill(Color.ttSuccess.opacity(0.8)).frame(width: 8, height: 8)
                            }
                            
                            Spacer()
                            
                            Text(step.language.uppercased())
                                .font(TTFont.badge)
                                .foregroundColor(.ttTextTertiary)
                            
                            Button(action: onCopy) {
                                HStack(spacing: TTSpacing.xxs) {
                                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                                        .font(.ttIcon(TTIcon.md))
                                    Text(isCopied ? "Copied!" : "Copy")
                                        .font(TTFont.labelSmall)
                                }
                                .foregroundColor(isCopied ? .ttSuccess : .ttTextSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, TTSpacing.chromeInsetH)
                        .padding(.vertical, TTSpacing.sm)
                        .background(Color(nsColor: NSColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1.0)))
                        
                        // Code content
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(step.code)
                                .font(TTFont.codeMedium)
                                .foregroundColor(.ttTextPrimary)
                                .textSelection(.enabled)
                                .padding(TTSpacing.chromeInsetH)
                        }
                        .background(Color(nsColor: NSColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1.0)))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.ttBorder.opacity(0.3), lineWidth: 1)
                    )
                    
                    // Note callout
                    if let note = step.note {
                        HStack(spacing: TTSpacing.sm) {
                            Image(systemName: "lightbulb.fill")
                                .font(.ttIcon(TTIcon.lg))
                                .foregroundColor(.ttWarning)
                            Text(note)
                                .font(TTFont.bodySmall)
                                .foregroundColor(.ttTextSecondary)
                        }
                        .padding(.horizontal, TTSpacing.chromeInsetH)
                        .padding(.vertical, TTSpacing.inputPaddingH)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.ttWarning.opacity(0.06))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Color.ttWarning.opacity(0.15), lineWidth: 1)
                                )
                        )
                    }
                }
                .padding(.leading, TTSpacing.nestIndent) // Align with step title
                .padding(.bottom, TTSpacing.chromeInsetH)
            }
            
            // Divider
            if step.number < 6 {
                Divider()
                    .background(Color.ttBorder.opacity(0.3))
                    .padding(.leading, TTSpacing.nestIndent)
            }
        }
    }
}

// MARK: - Model
struct IntegrationStep: Identifiable {
    let number: Int
    let title: String
    let description: String
    let code: String
    let language: String
    let note: String?
    
    var id: Int { number }
}

#Preview {
    IntegrationGuideView()
        .environment(DeviceDataStore())
        .frame(width: 800, height: 900)
        .preferredColorScheme(.dark)
}
