//
//  SidebarView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//

import AppKit
import SwiftUI

struct SidebarView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore
    @Environment(ConnectionViewModel.self) private var connection
    /// One-shot flag after window chrome settles (does not remount the view).
    @State private var chromeLayoutSettled = false

    /// Unified-compact titlebar + traffic lights sit over the sidebar when
    /// `fullSizeContentView` is on. Real layout child (not padding) so first
    /// NavigationSplitView pass cannot collapse clearance to zero.
    private static let titlebarClearance: CGFloat = 38
    
    var body: some View {
        // No GeometryReader: first-pass size is often 0×0 in NavigationSplitView while
        // the window first opens, which collapsed branding + the status card until a
        // later layout pass forced remeasure.
        VStack(spacing: 0) {
            Color.clear
                .frame(height: Self.titlebarClearance)
                .accessibilityHidden(true)

            // Fixed chrome — always visible, never collapses.
            // Pulled out of ScrollView because NavigationSplitView's
            // first layout pass can propose zero height to ScrollView
            // before fullSizeContentView is applied by AppWindowChrome.
            brandingHeader
            serverControlCard

            // Scrollable section — devices, navigation, bottom actions
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: TTSpacing.md) {
                        // D1: one row per device (new transport). Legacy section stays until D3.
                        DevicePickerView(connection: connection, onPair: { connection.startPairing() })
                        connectedDevicesSection
                        navigationSection
                    }
                    .padding(.horizontal, TTSpacing.md)
                    .padding(.top, TTSpacing.chromeInsetV)
                    .padding(.bottom, TTSpacing.sm)

                    bottomActions
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.ttBackground)
        // Harmless dependency so a post-chrome settle triggers one extra layout pass
        // without destroying @State (unlike .id remount).
        .opacity(chromeLayoutSettled ? 1.0 : 0.999)
        .onAppear {
            scheduleChromeSettleLayoutPass()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ttbWindowChromeDidApply)) { _ in
            scheduleChromeSettleLayoutPass()
        }
    }

    /// After `fullSizeContentView` is applied asynchronously, force SwiftUI layout passes.
    /// Two passes: immediate (catches most cases) + 200ms delayed (catches late window chrome).
    private func scheduleChromeSettleLayoutPass() {
        guard !chromeLayoutSettled else { return }
        DispatchQueue.main.async {
            chromeLayoutSettled = true
        }
    }
    
    // MARK: - Branding

    private var brandingHeader: some View {
        HStack(spacing: TTSpacing.md) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: TTSpacing.compactBrandIcon, height: TTSpacing.compactBrandIcon)
                .accessibilityHidden(true)
            
            VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                HStack(spacing: TTSpacing.xs) {
                    Text(AppBrand.name)
                        .font(TTFont.labelLarge)
                        .foregroundColor(.ttTextPrimary)
                        .lineLimit(1)

                    Text(AppBrand.versionLabel)
                        .font(TTFont.badge)
                        .foregroundColor(.ttTextSecondary)
                        .padding(.horizontal, TTSpacing.xs)
                        .padding(.vertical, TTSpacing.xxxs)
                        .background(Capsule().fill(Color.ttSurface))
                        .fixedSize()
                }

                Text(AppBrand.tagline)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: 0)
        }
        .padding(.horizontal, TTSpacing.md)
        .padding(.top, TTSpacing.sm)
        .padding(.bottom, TTSpacing.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(AppBrand.name). \(AppBrand.tagline). \(AppBrand.versionLabel)")
    }
    
    // MARK: - Link Status

    private var serverControlCard: some View {
        return VStack(alignment: .leading, spacing: TTSpacing.md) {
            HStack(spacing: TTSpacing.inputPaddingH) {
                ZStack {
                    Circle()
                        .fill(serverStatusColor.opacity(0.14))

                    Image(systemName: serverStatusIcon)
                        .font(.ttIcon(TTIcon.xl))
                        .fontWeight(.semibold)
                        .foregroundColor(serverStatusColor)
                }
                .frame(width: TTSpacing.statusBarHeight, height: TTSpacing.statusBarHeight)
                
                VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                    HStack(spacing: TTSpacing.xs) {
                        Text(serverStatusTitle)
                            .font(TTFont.labelMedium)
                            .foregroundColor(.ttTextPrimary)
                            .lineLimit(1)

                        Text(serverStatusLabel)
                            .font(TTFont.badge)
                            .foregroundColor(serverStatusColor)
                            .padding(.horizontal, TTSpacing.xs)
                            .padding(.vertical, TTSpacing.xxxs)
                            .background(Capsule().fill(serverStatusColor.opacity(0.12)))
                            .fixedSize()
                    }

                    Text(serverStatusSubtitle)
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                
                Spacer(minLength: 0)
            }
            
            // USB and Simulator are listened for from launch (AC-2): no Start / Stop.
            HStack(spacing: TTSpacing.xs) {
                DeviceSessionMenuButton(showsLabel: true)
            }

            Button(action: { dataStore.retrySelected() }) {
                Label("Retry Connection", systemImage: AppIcon.reconnect)
                    .font(TTFont.labelSmall)
                    .foregroundColor(canRetry ? .ttWarning : .ttTextMuted)
                    .frame(maxWidth: .infinity, minHeight: TTSpacing.accessibleControlHit)
                    .background(secondaryControlBackground)
            }
            .buttonStyle(.plain)
            .disabled(!canRetry)
            .help("Retry the selected device now (keeps logs)")
            .accessibilityLabel("Retry Connection")
        }
        .padding(TTSpacing.md)
        .background(
            RoundedRectangle(cornerRadius: TTRadius.lg)
                .fill(Color.ttSurface.opacity(0.72))
                .overlay(
                    RoundedRectangle(cornerRadius: TTRadius.lg)
                        .stroke(Color.ttBorder.opacity(0.65), lineWidth: 1)
                )
        )
        .padding(.horizontal, TTSpacing.md)
        .padding(.bottom, TTSpacing.sm)
        .accessibilityElement(children: .contain)
    }

    private var secondaryControlBackground: some View {
        RoundedRectangle(cornerRadius: TTRadius.sm)
            .fill(Color.ttBackground.opacity(0.72))
            .overlay(
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .stroke(Color.ttBorder.opacity(0.5), lineWidth: 1)
            )
    }

    private var canRetry: Bool {
        guard let d = dataStore.selectedDevice else { return false }
        return !d.isImported && !d.isOnline
    }

    private var serverStatusColor: Color {
        if dataStore.selectedDevice?.isLinkWarning == true { return .ttWarning }
        return dataStore.onlineDevices.isEmpty ? .ttTextTertiary : .ttSuccess
    }

    private var serverStatusIcon: String {
        dataStore.onlineDevices.isEmpty ? AppIcon.connectionOffline : AppIcon.connectionHealth
    }

    private var serverStatusLabel: String {
        dataStore.onlineDevices.isEmpty ? "WAITING" : "ONLINE"
    }

    private var serverStatusTitle: String {
        dataStore.onlineDevices.isEmpty ? "Waiting for a device" : "Connected"
    }

    private var serverStatusSubtitle: String {
        if let d = dataStore.onlineDevices.first {
            let more = dataStore.onlineDevices.count - 1
            return d.displayName + (more > 0 ? "  +\(more)" : "")
        }
        return "Plug in a device or run an app in Simulator"
    }

    // MARK: - Connected Devices
    private var connectedDevicesSection: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xs) {
            HStack {
                Text("CONNECTED DEVICES")
                    .font(TTFont.sidebarHeader)
                    .foregroundColor(.ttTextTertiary)
                    .tracking(0.8)
                
                Spacer()
                
                Text("\(dataStore.onlineDevices.count)")
                    .font(TTFont.badge)
                    .foregroundColor(.ttPrimary)
                    .padding(.horizontal, TTSpacing.xs)
                    .padding(.vertical, TTSpacing.xxxs)
                    .background(
                        Capsule()
                            .fill(Color.ttPrimary.opacity(0.15))
                    )
            }
            
            if dataStore.connectedDevices.isEmpty {
                // No devices — show network hint
                VStack(alignment: .leading, spacing: TTSpacing.xs) {
                    HStack(spacing: TTSpacing.sm) {
                        Image(systemName: AppIcon.connectionOffline)
                            .font(.ttIcon(TTIcon.lg))
                            .foregroundColor(.ttTextTertiary)
                        Text("No devices found")
                            .font(TTFont.bodySmall)
                            .foregroundColor(.ttTextTertiary)
                    }
                    
                    Button(action: { appState.selectedTab = .connectionHealth }) {
                        Text("View Diagnostics →")
                            .font(TTFont.labelSmall)
                            .foregroundColor(.ttPrimary)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, TTSpacing.controlHit)
                }
                .padding(.vertical, TTSpacing.sm)
                .padding(.horizontal, TTSpacing.xxs)
            } else {
                ForEach(dataStore.connectedDevices) { session in
                    DeviceRowView(
                        session: session,
                        isSelected: dataStore.selectedDeviceId == session.id,
                        now: dataStore.uiNow
                    )
                    .onTapGesture {
                        dataStore.selectedDeviceId = session.id
                        appState.selectedTab = .device
                    }
                }
            }
        }
    }
    
    // MARK: - Navigation
    private var navigationSection: some View {
        VStack(spacing: TTSpacing.xxs) {
            ForEach(SidebarSection.allCases) { section in
                SidebarItemView(
                    section: section,
                    isSelected: appState.selectedSidebarItem == section,
                    badge: badgeCount(for: section)
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        appState.selectedSidebarItem = section
                        switch section {
                        case .devices:          appState.selectedTab = .device
                        case .logs:             appState.selectedTab = .console
                        case .network:          appState.selectedTab = .network
                        case .performance:      appState.selectedTab = .performance
                        case .devtools:         appState.openDevToolsMenu()
                        case .connectionHealth: appState.selectedTab = .connectionHealth
                        }
                    }
                }
            }
        }
    }
    
    private func badgeCount(for section: SidebarSection) -> Int? {
        switch section {
        case .devices:          return dataStore.onlineDevices.count > 0 ? dataStore.onlineDevices.count : nil
        case .logs:             return dataStore.totalConsoleLogs > 0 ? dataStore.totalConsoleLogs : nil
        case .network:          return dataStore.totalAPILogs > 0 ? dataStore.totalAPILogs : nil
        case .performance:      return nil
        case .devtools:         return nil
        case .connectionHealth: return nil
        }
    }
    
    // MARK: - Bottom Actions
    private var bottomActions: some View {
        VStack(spacing: TTSpacing.sm) {
            Divider()
                .overlay(Color.ttBorder)
            
            // Use SettingsLink / openSettings — private showSettingsWindow: is unreliable
            HStack(spacing: 0) {
                SettingsLink {
                    Label("SETTINGS", systemImage: AppIcon.settings)
                        .font(TTFont.sidebarItem)
                        .foregroundColor(.ttTextSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open Settings (⌘,)")
                .padding(.horizontal, TTSpacing.lg)
                .padding(.vertical, TTSpacing.xs)
            }
            
            HStack(spacing: 0) {
                Button(action: {
                    appState.selectedTab = .guide
                }) {
                    Label("INTEGRATION GUIDE", systemImage: AppTab.guide.icon)
                        .font(TTFont.sidebarItem)
                        .foregroundColor(appState.selectedTab == .guide ? .ttPrimary : .ttTextSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, TTSpacing.lg)
                .padding(.vertical, TTSpacing.xs)
            }
        }
        .padding(.bottom, TTSpacing.md)
    }
}

// MARK: - Device Row
struct DeviceRowView: View {
    let session: DeviceSession
    var isSelected: Bool = false
    /// Shared connection clock from DeviceDataStore (optional; falls back to Date()).
    var now: Date = Date()

    private var online: Bool { session.isOnline }
    private var warning: Bool { session.isLinkWarning }

    var body: some View {
        HStack(spacing: TTSpacing.inputPaddingH) {
            // Device icon
            ZStack {
                RoundedRectangle(cornerRadius: TTRadius.md)
                    .fill(online ? Color.ttSuccess.opacity(0.12) : Color.ttSurface.opacity(0.55))
                    .frame(width: TTSpacing.statusBarHeight, height: TTSpacing.statusBarHeight)
                
                Image(systemName: session.isSimulator ? AppIcon.simulator : AppIcon.device)
                    .font(.ttIcon(TTIcon.xl))
                    .foregroundColor(online ? .ttSuccess : .ttTextTertiary)
            }
            
            VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                Text(session.displayName)
                    .font(TTFont.labelMedium)
                    .foregroundColor(isSelected ? .ttPrimary : .ttTextPrimary)
                    .lineLimit(1)
                
                Text(session.osVersionString)
                    .font(TTFont.labelSmall)
                    .foregroundColor(.ttTextTertiary)
            }
            
            Spacer()

            // Connection channel (Phase 9) — Bonjour vs Relay, kept even while offline so the
            // last-known channel stays visible alongside the status dot below. Hover for the
            // full "Bonjour (Mạng nội bộ)"-style explanation (ChannelChip's `.help()`).
            ChannelChip(channel: session.connectionChannel, style: .compact)
                .opacity(online ? 1.0 : 0.45)

            // Status: green / amber / offline
            Circle()
                .fill(online ? (warning ? Color.ttWarning : Color.ttSuccess) : Color.ttTextTertiary)
                .frame(width: TTSpacing.xs, height: TTSpacing.xs)
        }
        .padding(.horizontal, TTSpacing.sm)
        .padding(.vertical, TTSpacing.xs)
        .background(
            RoundedRectangle(cornerRadius: TTRadius.md)
                .fill(isSelected ? Color.ttPrimary.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Updated Sidebar Item with Badge
struct SidebarItemView: View {
    let section: SidebarSection
    let isSelected: Bool
    var badge: Int? = nil
    let action: () -> Void

    private var iconColor: Color {
        return isSelected ? .ttPrimary : .ttTextTertiary
    }

    private var titleColor: Color {
        return isSelected ? .ttPrimary : .ttTextSecondary
    }
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpacing.inputPaddingH) {
                Image(systemName: section.icon)
                    .font(.ttIcon(TTIcon.xl))
                    .foregroundColor(iconColor)
                    .frame(width: 20)
                
                Text(section.rawValue)
                    .font(TTFont.sidebarItem)
                    .foregroundColor(titleColor)
                
                Spacer()
                
                if let badge = badge {
                    Text("\(badge)")
                        .font(TTFont.badge)
                        .foregroundColor(.ttTextTertiary)
                        .padding(.horizontal, TTSpacing.xs)
                        .padding(.vertical, TTSpacing.xxxs)
                        .background(
                            Capsule()
                                .fill(Color.ttSurface)
                        )
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TTSidebarItemStyle(isSelected: isSelected))
        .help(section.rawValue)
        .accessibilityLabel(section.rawValue)
        .accessibilityHint("Open \(section.rawValue)")
    }
}

#Preview("Sidebar · tall") {
    SidebarView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .frame(width: 240, height: 800)
        .preferredColorScheme(.dark)
}

#Preview("Sidebar · short · server stopped") {
    SidebarView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .frame(width: 240, height: 520)
        .preferredColorScheme(.dark)
}
