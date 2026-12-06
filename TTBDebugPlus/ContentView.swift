//
//  ContentView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Hardened 2026-07-10: full deviceId mirror, drive sync from DeviceDataStore.uiNow
//  (no private 5s timer). Unified window chrome (no light titlebar strip).
//

import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore
    @Environment(ConnectionViewModel.self) private var connection
    @Environment(DesignSystemConfig.self) private var designConfig
    @Environment(\.colorScheme) private var colorScheme
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        // Establish dependency so Apply (layout metrics) re-evaluates TTFont/TTSpacing readers.
        let _ = designConfig.appliedRevision
        NavigationSplitView(columnVisibility: $columnVisibility) {
            // MARK: - Sidebar
            // Keep server chrome (Start/Stop) outside any split-view list chrome.
            // min width fits the device picker + tool icons.
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
                .background(Color.ttBackground)
        } detail: {
            // MARK: - Main Content Area
            VStack(spacing: 0) {
                // Top Tab Bar
                TabBarView()

                // Content area based on selected tab
                mainContentView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Bottom Status Bar
                StatusBarView()
            }
            .background(Color.ttBackground)
        }
        .navigationSplitViewStyle(.balanced)
        .background(Color.ttBackground)
        // Empty system titles — they paint black on transparent titlebars.
        // Custom toolbar label uses explicit design-system white.
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                windowTitleLabel
            }
            // D1 (AC-29): state + path + reason; hidden until a device is picked.
            ToolbarItem(placement: .primaryAction) {
                if let chip = connection.chip {
                    ConnectionStatusChip(model: chip) { appState.selectedTab = .connectionHealth }
                }
            }
        }
        .toolbarBackground(Color.ttBackground, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .toolbarColorScheme(colorScheme == .light ? .light : .dark, for: .windowToolbar)
        .appWindowChrome(
            prefersDark: colorScheme != .light,
            title: AppBrand.name,
            subtitle: AppBrand.tagline
        )
        .sheet(item: Binding(
            get: { appState.pendingTemplateDraft },
            set: { appState.pendingTemplateDraft = $0 }
        )) { draft in
            SaveTemplateSheet(draft: draft)
        }
        // D2: one pairing sheet for the window (picker, Connection Health, device menu).
        .pairingSheet(connection)
        .onAppear {
            syncAppStateFromDeviceDataStore()
        }
        .onChange(of: dataStore.totalAPILogs) {
            syncAppStateFromDeviceDataStore()
        }
        .onChange(of: dataStore.totalConsoleLogs) {
            syncAppStateFromDeviceDataStore()
        }
        .onChange(of: dataStore.totalPerformanceMetrics) {
            syncAppStateFromDeviceDataStore()
        }
        .onChange(of: dataStore.connectedDevices.count) {
            syncAppStateFromDeviceDataStore()
        }
        .onChange(of: dataStore.selectedDeviceId) {
            syncAppStateFromDeviceDataStore()
        }
        // Shared connection clock — refreshes isOnline / metrics without a private Timer
        .onChange(of: dataStore.uiNow) {
            syncAppStateFromDeviceDataStore()
        }
    }

    /// Title + tagline for the window chrome — design-system adaptive tokens.
    private var windowTitleLabel: some View {
        VStack(alignment: .leading, spacing: TTSpacing.hairline) {
            Text(AppBrand.name)
                .font(TTFont.labelLarge)
                .foregroundColor(.ttTextPrimary)
            Text(AppBrand.tagline)
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextSecondary)
        }
        .padding(.leading, TTSpacing.xxxs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(AppBrand.name), \(AppBrand.tagline)")
    }

    @ViewBuilder
    private var mainContentView: some View {
        switch appState.selectedTab {
        case .console:
            ConsoleView()
        case .network:
            NetworkView()
        case .device:
            DeviceView()
        case .performance:
            PerformanceView()
        case .devtools:
            DevToolsView()
        case .feedback:
            FeedbackView()
        case .connectionHealth:
            ConnectionHealthView()
        case .guide:
            GuideContainerView()
        }
    }

    /// Sync DeviceDataStore's live data into AppState for views that still use it.
    /// Connection domain remains owned by DeviceDataStore (single source of truth).
    private func syncAppStateFromDeviceDataStore() {
        appState.hasOnlineDevice = !dataStore.onlineDevices.isEmpty
        appState.totalEvents = dataStore.totalAPILogs + dataStore.totalConsoleLogs
        appState.selectedDeviceId = dataStore.selectedDeviceId

        // Use full deviceId — shortId is display-only (avoids prefix collisions)
        appState.connectedDevices = dataStore.connectedDevices.map { session in
            ConnectedDevice(
                id: session.id,
                name: session.displayName,
                osVersion: session.osVersionString,
                appName: session.appNameString,
                appVersion: session.appVersionString ?? "Unknown",
                isConnected: session.isOnline,
                isSimulator: session.isSimulator
            )
        }

        if let perf = dataStore.selectedDevice?.latestPerformance {
            appState.memoryUsage = perf.memoryUsedMB
            appState.cpuUsage = perf.cpuUsage
        } else {
            appState.memoryUsage = 0
            appState.cpuUsage = 0
        }
    }
}

#Preview {
    ContentView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .frame(width: 1200, height: 800)
}
