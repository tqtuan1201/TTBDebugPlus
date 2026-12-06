//
//  TTBDebugPlusApp.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Production hardening 2026-07-10: safe UTType, appearance, session lifecycle, export UX.
//

import SwiftUI
import AppKit
import SwiftData
import UniformTypeIdentifiers

@main
struct TTBDebugPlusApp: App {
    @State private var appState = AppState()
    @State private var storageManager = StorageManager()
    /// One capture model for the window and the menu bar: screenshots land here whichever
    /// tab is open, and the Device tab keeps its gallery when you switch away and back.
    @State private var captureVM = ScreenCaptureViewModel()
    /// Tab models live here, not in the views, so switching tabs keeps their state.
    @State private var consoleVM = ConsoleViewModel()
    @State private var networkVM = NetworkViewModel()
    @State private var jsonEditorVM: JSONEditorViewModel
    @State private var localhostVM: LocalhostServersViewModel
    @State private var libraryStore = LibraryStore()
    @State private var tokenStore = TokenStore()
    /// D1: USB / Simulator / LAN / Relay behind the toolbar chip and device picker.
    @State private var connection: ConnectionViewModel
    /// D3: what the Console / Network / Device / Performance views read (LogStore-backed).
    @State private var dataStore: DeviceDataStore
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome: Bool = false
    /// Default follows macOS System Settings (user can force light/dark in app Settings).
    /// Key `appAppearance` supersedes legacy `appearance` (which defaulted to forced dark).
    @AppStorage("appAppearance") private var appearance: String = "system"
    @State private var showWelcome: Bool = false
    @State private var appErrorMessage: String?

    init() {
        let connection = ConnectionViewModel(controller: SessionController())
        _connection = State(initialValue: connection)
        let dataStore = DeviceDataStore(connection: connection)
        _dataStore = State(initialValue: dataStore)
        // AC-2: USB and Simulator devices show up without a click — also when the app
        // launches with its window closed and only the menu bar item is in use.
        let jsonEditorVM = JSONEditorViewModel()
        let localhostVM = LocalhostServersViewModel()
        _jsonEditorVM = State(initialValue: jsonEditorVM)
        _localhostVM = State(initialValue: localhostVM)
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            dataStore.start()
            Self.registerTerminateHandler(dataStore: dataStore, localhostVM: localhostVM, jsonEditorVM: jsonEditorVM)
        }
    }

    var body: some Scene {
        WindowGroup(id: "main-window") {
            ContentView()
                .environment(appState)
                .environment(dataStore)
                .environment(storageManager)
                .environment(libraryStore)
                .environment(tokenStore)
                .environment(connection)
                .environment(captureVM)
                .environment(consoleVM)
                .environment(networkVM)
                .environment(jsonEditorVM)
                .environment(localhostVM)
                .environment(DesignSystemConfig.shared)
                .modelContainer(libraryStore.container)
                .preferredColorScheme(preferredScheme)
                .frame(minWidth: 1000, minHeight: 700)
                .onAppear {
                    if !hasSeenWelcome {
                        showWelcome = true
                    }
                }
                .sheet(isPresented: $showWelcome) {
                    hasSeenWelcome = true
                } content: {
                    WelcomeSheet(isPresented: $showWelcome)
                }
                .alert("Operation Failed", isPresented: Binding(
                    get: { appErrorMessage != nil },
                    set: { if !$0 { appErrorMessage = nil } }
                )) {
                    Button("OK", role: .cancel) { appErrorMessage = nil }
                } message: {
                    Text(appErrorMessage ?? "")
                }
        }
        .defaultSize(width: 1400, height: 900)
        .windowResizability(.contentMinSize)
        // Compact unified titlebar so content canvas meets traffic lights without a light strip
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) { }

            CommandMenu("Navigate") {
                Button("Console") { appState.selectedTab = .console }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Network") { appState.selectedTab = .network }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Device") { appState.selectedTab = .device }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Performance") { appState.selectedTab = .performance }
                    .keyboardShortcut("4", modifiers: .command)
                Button("Dev Tools") { appState.openDevToolsMenu() }
                    .keyboardShortcut("5", modifiers: .command)
                Button("Feedback") { appState.selectedTab = .feedback }
                    .keyboardShortcut("6", modifiers: .command)
                Button("Connection Health") { appState.selectedTab = .connectionHealth }
                    .keyboardShortcut("7", modifiers: .command)
            }

            CommandMenu("Debug") {
                // One clear: the store (source of truth) and the Console's list. Network stays.
                Button("Clear Console") {
                    dataStore.clearConsoleLogs()
                    consoleVM.clearAll()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Capture Screenshot") {
                    captureVM.requestCapture(from: dataStore)
                }
                .disabled(dataStore.selectedDevice?.isOnline != true)
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Divider()

                Button("Export Session...") {
                    exportCurrentSession()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Button("Import Session...") {
                    importSession()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Divider()

                Button("Retry Connection") {
                    dataStore.retrySelected()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(dataStore.selectedDevice?.isImported ?? true)
            }

            CommandGroup(replacing: .help) {
                Button("Show Welcome Guide") {
                    showWelcome = true
                }

                Button("Integration Guide") {
                    appState.selectedTab = .guide
                }
                .keyboardShortcut("?", modifiers: .command)
            }
        }

        MenuBarExtra(
            dataStore.onlineDevices.isEmpty
                ? "DebugKit · Waiting for a device"
                : "DebugKit · \(dataStore.onlineDevices.count) device(s) connected",
            systemImage: dataStore.onlineDevices.isEmpty
                ? AppIcon.devToolsMode
                : AppIcon.connectionHealth
        ) {
            MenuBarView()
                .environment(appState)
                .environment(dataStore)
                .environment(captureVM)
                .environment(localhostVM)
                .environment(connection)
                .environment(tokenStore)
                .environment(DesignSystemConfig.shared)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(appState)
                .environment(dataStore)
                .environment(storageManager)
                .environment(DesignSystemConfig.shared)
                .preferredColorScheme(preferredScheme)
        }
    }

    private var preferredScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark": return .dark
        case "system": return nil // follow macOS appearance
        default: return nil // unknown → system (safe default)
        }
    }

    /// End session only on real app quit — not when a single window disappears.
    /// Registered once from `init`, so quitting from the menu bar with no window open
    /// still stops owned servers, saves the JSON draft and closes the sessions.
    private static func registerTerminateHandler(
        dataStore: DeviceDataStore,
        localhostVM: LocalhostServersViewModel,
        jsonEditorVM: JSONEditorViewModel
    ) {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [dataStore, localhostVM, jsonEditorVM] _ in
            MainActor.assumeIsolated {
                localhostVM.stopAllOwnedServers()
                jsonEditorVM.flushPersistence()
                dataStore.shutdown()
            }
        }
    }

    // MARK: - Session Export/Import (AC-21: `.ttbsession` = one session read from LogStore)

    private func exportCurrentSession() {
        guard let target = dataStore.exportableSession else {
            appErrorMessage = "No live session to export. Connect a device first, then try again."
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = target.suggestedName
        if let type = UTType(filenameExtension: "ttbsession") { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try await dataStore.exportSession(target.id, to: url)
                } catch {
                    appErrorMessage = "Could not export session: \(error.localizedDescription)"
                }
            }
        }
    }

    private func importSession() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = UTType(filenameExtension: "ttbsession").map { [$0] } ?? [.data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try await dataStore.importSession(from: url)
                } catch {
                    appErrorMessage = "Could not open session: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Notification Names
extension Notification.Name {
    static let captureScreenshot = Notification.Name("captureScreenshot")
    static let exportSession = Notification.Name("exportSession")
}
