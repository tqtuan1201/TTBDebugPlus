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
    @Environment(ScreenCaptureViewModel.self) private var captureVM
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
                TabBarView(showsBrand: columnVisibility == .detailOnly)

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
        // The app name lives once, in the sidebar brand header (window.title is
        // still set for Mission Control / accessibility by AppWindowChrome).
        .navigationTitle("")
        .toolbar {
            // D1 (AC-29): state + path + reason; hidden until a device is picked.
            ToolbarItem(placement: .primaryAction) {
                if let chip = connection.chip, let row = connection.selectedRow {
                    ConnectionStatusChip(model: chip,
                                         onOpenHealth: { appState.selectedTab = .connectionHealth },
                                         waited: { connection.waited(row.id) },
                                         hintPath: row.path)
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
            // Soft offline: stop recording when the selected device ages out.
            if captureVM.isRecording, dataStore.selectedDevice?.isOnline != true {
                captureVM.handleDeviceContextLost()
            }
        }
        // Screenshots are received here, not in DeviceView, so one taken with ⇧⌘C from
        // another tab (or the menu bar) still reaches the gallery.
        .onChange(of: dataStore.selectedDevice?.latestScreenshot?.timestamp) { _, newVal in
            if newVal != nil, let screenshot = dataStore.selectedDevice?.latestScreenshot {
                captureVM.handleScreenshotReceived(screenshot)
            }
        }
        .onChange(of: dataStore.selectedDeviceId) { _, _ in
            // Device switch / disconnect: stop recording, no cross-device frames.
            captureVM.handleDeviceContextLost()
        }
    }

    /// Title + tagline for the window chrome — design-system adaptive tokens.
    @ViewBuilder
    private var mainContentView: some View {
        switch appState.selectedTab {
        case .console:
            ConsoleView()
        case .network:
            NetworkView()
        case .device:
            DeviceView(captureVM: captureVM)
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
    /// Runs on every clock tick, so it writes a field only when the value changed.
    /// An Observation write notifies every view that reads the field, even if the value is equal.
    private func syncAppStateFromDeviceDataStore() {
        assignIfChanged(\.hasOnlineDevice, !dataStore.onlineDevices.isEmpty)
        assignIfChanged(\.totalEvents, dataStore.totalAPILogs + dataStore.totalConsoleLogs)
        assignIfChanged(\.selectedDeviceId, dataStore.selectedDeviceId)

        // Use full deviceId — shortId is display-only (avoids prefix collisions)
        let devices = dataStore.connectedDevices.map { session in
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
        assignIfChanged(\.connectedDevices, devices)

        let perf = dataStore.selectedDevice?.latestPerformance
        assignIfChanged(\.memoryUsage, perf?.memoryUsedMB ?? 0)
        assignIfChanged(\.cpuUsage, perf?.cpuUsage ?? 0)
    }

    private func assignIfChanged<V: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppState, V>, _ value: V) {
        if appState[keyPath: keyPath] != value { appState[keyPath: keyPath] = value }
    }
}

#Preview {
    ContentView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .environment(ScreenCaptureViewModel())
        .environment(ConsoleViewModel())
        .environment(NetworkViewModel())
        .environment(JSONEditorViewModel())
        .environment(LocalhostServersViewModel())
        .frame(width: 1200, height: 800)
}
