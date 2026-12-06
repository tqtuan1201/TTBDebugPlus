//
//  MenuBarView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-29.
//  Menu bar extra content — quick access to server status, devices, and actions
//

import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore
    @Environment(ScreenCaptureViewModel.self) private var captureVM
    @Environment(DesignSystemConfig.self) private var designConfig
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var toolSearchText = ""
    @State private var selectedPopoverTool: DevTool?
    @State private var isToolPopoverPresented = false
    @State private var launchAtLogin = LaunchAtLoginService.shared
    
    private var availableDevToolCount: Int {
        DevTool.allCases.filter(\.isAvailable).count
    }
    
    private var filteredDevTools: [DevTool] {
        let query = toolSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return DevTool.allCases }
        
        return DevTool.allCases.filter { tool in
            tool.menuTitle.lowercased().contains(query)
            || tool.rawValue.lowercased().contains(query)
            || tool.menuDescription.lowercased().contains(query)
        }
    }
    
    private var devToolListHeight: CGFloat {
        let visibleRows = min(max(filteredDevTools.count, 1), 5)
        return CGFloat(visibleRows * 46) + 12
    }
    
    /// D3: USB / Simulator / LAN / Relay connect by themselves — the panel shows what is
    /// connected instead of a Start / Stop server switch.
    private var serverStatusDetail: String {
        let online = dataStore.onlineDevices
        if let first = online.first {
            let rest = online.count > 1 ? " +\(online.count - 1)" : ""
            return "\(first.displayName) · \(first.connectionChannel.badgeLabel)\(rest)"
        }
        return "Plug in a device or run an app in Simulator"
    }

    private var serverModeTitle: String {
        dataStore.onlineDevices.isEmpty ? "Waiting for a device" : "Connected"
    }

    private var serverModeColor: Color {
        dataStore.onlineDevices.isEmpty ? .ttTextMuted : .ttSuccess
    }

    private var headerAccessibilityLabel: String {
        let onlineCount = dataStore.onlineDevices.count
        let deviceStatus = onlineCount == 0 ? "No devices online" : "\(onlineCount) devices online"
        return "\(AppBrand.name). \(AppBrand.tagline). \(AppBrand.versionLabel). \(deviceStatus)"
    }
    
    var body: some View {
        // Re-render when layout metrics are Applied (typography / spacing).
        let _ = designConfig.appliedRevision
        VStack(spacing: 0) {
            // MARK: - Header
            headerSection
            
            // MARK: - Server Status (primary control — full-width Start/Stop + tools)
            serverStatusSection
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            // MARK: - Connected Devices
            devicesSection
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            // MARK: - Dev Tools
            devToolsSection
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            // MARK: - Quick Actions
            quickActionsSection
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            // MARK: - App Actions
            appActionsSection
        }
        .padding(.top, TTSpacing.sm)
        .padding(.bottom, TTSpacing.lg)
        .frame(width: TTSpacing.menuBarPanelWidth)
        // Match app canvas — solid design token (no system/primary wash)
        .background(Color.ttBackground)
        .popover(isPresented: $isToolPopoverPresented, arrowEdge: .trailing) {
            if let selectedPopoverTool {
                MenuBarToolPopoverContent(
                    tool: selectedPopoverTool,
                    onOpenInMainWindow: {
                        openPopoverToolInMainWindow()
                    },
                    onClose: {
                        isToolPopoverPresented = false
                    }
                )
            }
        }
        .onAppear {
            launchAtLogin.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }
    
    // MARK: - Header
    
    private var headerSection: some View {
        HStack(spacing: TTSpacing.md) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: TTSpacing.compactBrandIcon, height: TTSpacing.compactBrandIcon)
                .accessibilityHidden(true)
            
            VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                Text(AppBrand.name)
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
                    .lineLimit(1)
                
                Text(AppBrand.tagline)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: TTSpacing.xxs) {
                Text(AppBrand.versionLabel)
                    .font(TTFont.codeSmall)
                    .foregroundColor(.ttTextSecondary)
                    .padding(.horizontal, TTSpacing.xs)
                    .padding(.vertical, TTSpacing.xxxs)
                    .background(Capsule().fill(Color.ttSurface))

                if dataStore.onlineDevices.count > 0 {
                    Label("\(dataStore.onlineDevices.count)", systemImage: AppIcon.device)
                        .font(TTFont.labelSmall)
                        .foregroundColor(.ttSuccess)
                        .accessibilityLabel("\(dataStore.onlineDevices.count) devices online")
                }
            }
        }
        .padding(.horizontal, TTSpacing.md)
        .padding(.bottom, TTSpacing.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(headerAccessibilityLabel)
    }
    
    // MARK: - Server Status
    // Vertical stack matching main-window sidebar + attached design:
    // title → status line → icon tool row (never clipped).
    
    private var serverStatusSection: some View {
        VStack(alignment: .leading, spacing: TTSpacing.md) {
            VStack(alignment: .leading, spacing: TTSpacing.xxs) {
                HStack(spacing: TTSpacing.xs) {
                    Image(systemName: serverModeIcon)
                        .font(TTFont.labelMedium)
                        .foregroundColor(serverModeColor)
                        .frame(width: TTIcon.lg)

                    Text(serverModeTitle)
                        .font(TTFont.labelLarge)
                        .foregroundColor(.ttTextPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    Text(serverStatusLabel)
                        .font(TTFont.badge)
                        .foregroundColor(serverModeColor)
                        .padding(.horizontal, TTSpacing.xs)
                        .padding(.vertical, TTSpacing.xxxs)
                        .background(Capsule().fill(serverModeColor.opacity(0.12)))
                }

                Text(serverStatusDetail)
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            
            // Secondary server tools — fixed min height so icons never clip at panel edge
            HStack(spacing: TTSpacing.xs) {
                DeviceSessionMenuButton(showsLabel: true, opensMainWindowToPair: true)

                Button(action: { dataStore.retrySelected() }) {
                    Label("Retry", systemImage: AppIcon.reconnect)
                        .font(TTFont.labelSmall)
                        .foregroundColor(canRetry ? .ttWarning : .ttTextMuted)
                        .frame(maxWidth: .infinity, minHeight: TTSpacing.accessibleControlHit)
                        .background(menuBarSecondaryControlBackground)
                }
                .buttonStyle(.plain)
                .disabled(!canRetry)
                .help("Reconnect to the selected device now (logs are kept)")
                .accessibilityLabel("Retry connection")
            }
        }
        .padding(.horizontal, TTSpacing.md)
        .padding(.vertical, TTSpacing.md)
        .background(
            RoundedRectangle(cornerRadius: TTRadius.lg)
                .fill(Color.ttSurface.opacity(0.72))
                .overlay(
                    RoundedRectangle(cornerRadius: TTRadius.lg)
                        .stroke(Color.ttBorder.opacity(0.65), lineWidth: 1)
                )
        )
        .padding(.horizontal, TTSpacing.md)
        .padding(.bottom, TTSpacing.xxs)
        .accessibilityElement(children: .contain)
    }

    private var serverModeIcon: String {
        dataStore.onlineDevices.isEmpty ? AppIcon.connectionOffline : AppIcon.connectionHealth
    }

    private var serverStatusLabel: String {
        dataStore.onlineDevices.isEmpty ? "WAITING" : "ONLINE"
    }

    private var canRetry: Bool {
        guard let d = dataStore.selectedDevice else { return false }
        return !d.isImported
    }

    private var menuBarSecondaryControlBackground: some View {
        RoundedRectangle(cornerRadius: TTRadius.sm)
            .fill(Color.ttBackground.opacity(0.72))
            .overlay(
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .stroke(Color.ttBorder.opacity(0.5), lineWidth: 1)
            )
    }
    
    // MARK: - Devices
    
    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xxs) {
            Text("CONNECTED DEVICES")
                .font(TTFont.labelSmall)
                .foregroundColor(.ttTextSecondary)
                .tracking(0.5)
                .padding(.horizontal, TTSpacing.md)
            
            if dataStore.connectedDevices.isEmpty {
                HStack(spacing: TTSpacing.xs) {
                    Image(systemName: AppIcon.connectionOffline)
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                    Text("No devices connected")
                        .font(TTFont.bodySmall)
                        .foregroundColor(.ttTextSecondary)
                }
                .padding(.horizontal, TTSpacing.md)
                .padding(.vertical, TTSpacing.xxs)
            } else {
                ForEach(dataStore.connectedDevices) { session in
                    MenuBarDeviceRow(session: session)
                }
            }
        }
    }
    
    // MARK: - Dev Tools
    
    private var devToolsSection: some View {
        VStack(alignment: .leading, spacing: TTSpacing.sm) {
            HStack(spacing: TTSpacing.xs) {
                Text("DEV TOOLS")
                    .font(TTFont.labelSmall)
                    .foregroundColor(.ttTextSecondary)
                    .tracking(0.5)
                
                Spacer()
                
                Text("\(availableDevToolCount)/\(DevTool.allCases.count)")
                    .font(TTFont.badge)
                    .foregroundColor(.ttPrimary)
                    .padding(.horizontal, TTSpacing.xs)
                    .padding(.vertical, TTSpacing.xxxs)
                    .background(Capsule().fill(Color.ttPrimary.opacity(0.12)))
            }
            .padding(.horizontal, TTSpacing.md)
            
            HStack(spacing: TTSpacing.rowVertical) {
                Image(systemName: "magnifyingglass")
                    .font(.ttIcon(TTIcon.md))
                    .fontWeight(.semibold)
                    .foregroundColor(.ttTextSecondary)
                
                TextField("Search tools", text: $toolSearchText)
                    .textFieldStyle(.plain)
                    .font(TTFont.bodyMedium)
                    .foregroundColor(.ttTextPrimary)
                
                if !toolSearchText.isEmpty {
                    Button(action: { toolSearchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ttIcon(TTIcon.md))
                    .fontWeight(.semibold)
                            .foregroundColor(.ttTextSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, TTSpacing.inputPaddingH)
            .padding(.vertical, TTSpacing.rowVertical)
            .background(
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .fill(Color.ttSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: TTRadius.sm)
                            .stroke(Color.ttBorder.opacity(0.6), lineWidth: 1)
                    )
            )
            .padding(.horizontal, TTSpacing.md)
            
            VStack(spacing: 0) {
                HStack {
                    Text(toolSearchText.isEmpty ? "All tools" : "Search results")
                        .font(TTFont.labelSmall)
                        .foregroundColor(.ttTextTertiary)
                    
                    Spacer()
                    
                    Text("\(filteredDevTools.count)")
                        .font(TTFont.badge)
                        .foregroundColor(.ttTextTertiary)
                }
                .padding(.horizontal, TTSpacing.inputPaddingH)
                .padding(.vertical, TTSpacing.xs)
                
                Divider()
                    .overlay(Color.ttBorder)
                
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: TTSpacing.xxxs) {
                        if filteredDevTools.isEmpty {
                            HStack(spacing: TTSpacing.rowVertical) {
                                Image(systemName: "magnifyingglass")
                                    .font(TTFont.bodySmall)
                                    .foregroundColor(.ttTextTertiary)
                                Text("No matching tools")
                                    .font(TTFont.bodySmall)
                                    .foregroundColor(.ttTextTertiary)
                                Spacer()
                            }
                            .padding(.horizontal, TTSpacing.inputPaddingH)
                            .padding(.vertical, TTSpacing.chromeInsetV)
                        } else {
                            ForEach(filteredDevTools) { tool in
                                MenuBarDevToolRow(
                                    tool: tool,
                                    isSelected: selectedPopoverTool == tool && isToolPopoverPresented
                                ) {
                                    openDevToolPopover(tool)
                                }
                            }
                        }
                    }
                    .padding(TTSpacing.xs)
                }
            }
            .frame(height: devToolListHeight + 29)
            .background(
                RoundedRectangle(cornerRadius: TTRadius.md)
                    .fill(Color.ttSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: TTRadius.md)
                            .stroke(Color.ttBorder.opacity(0.6), lineWidth: 1)
                    )
            )
            .padding(.horizontal, TTSpacing.md)
            
            MenuBarActionButton(
                icon: AppIcon.devTools,
                title: "All Dev Tools",
                shortcut: "⌘5"
            ) {
                openDevToolsMenu()
            }
        }
    }
    
    // MARK: - Quick Actions
    
    private var quickActionsSection: some View {
        VStack(spacing: TTSpacing.xxxs) {
            MenuBarActionButton(
                icon: AppIcon.clearLogs,
                title: "Clear All Logs",
                shortcut: "⌘K"
            ) {
                dataStore.clearAllLogs()
            }
            
            MenuBarActionButton(
                icon: AppIcon.screenshot,
                title: "Capture Screenshot",
                shortcut: "⇧⌘C"
            ) {
                captureVM.requestCapture(from: dataStore)
            }
        }
    }
    
    // MARK: - App Actions
    
    private var appActionsSection: some View {
        VStack(spacing: TTSpacing.xxxs) {
            MenuBarActionButton(
                icon: AppIcon.mainWindow,
                title: "Open Full App",
                shortcut: ""
            ) {
                activateMainWindow()
            }
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            launchAtLoginSetting
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            MenuBarActionButton(
                icon: AppIcon.settings,
                title: "Preferences...",
                shortcut: "⌘,"
            ) {
                openAppSettings()
            }
            
            Divider()
                .padding(.vertical, TTSpacing.xxs)
            
            MenuBarActionButton(
                icon: AppIcon.quit,
                title: "Quit DebugKit",
                shortcut: "⌘Q",
                isDestructive: true
            ) {
                NSApplication.shared.terminate(nil)
            }
        }
    }
    
    private var launchAtLoginSetting: some View {
        VStack(alignment: .leading, spacing: TTSpacing.xxs) {
            MenuBarToggleRow(
                icon: "power",
                title: "Open at Login",
                detail: launchAtLogin.detailMessage,
                isOn: launchAtLogin.isEnabled,
                isEnabled: launchAtLogin.isToggleAvailable
            ) {
                launchAtLogin.setEnabled(!launchAtLogin.isEnabled)
            }

            if launchAtLogin.shouldOfferSystemSettingsLink {
                Button {
                    launchAtLogin.openSystemSettingsLoginItems()
                } label: {
                    Text("Open Login Items…")
                        .font(TTFont.labelSmall)
                        .foregroundColor(.ttPrimary)
                }
                .buttonStyle(.plain)
                .padding(.leading, TTSpacing.controlMinHeight)
                .accessibilityLabel("Open System Settings Login Items")
            }
        }
        .padding(.horizontal, TTSpacing.sm)
    }
    
    // MARK: - Navigation
    
    private func openDevTool(_ tool: DevTool) {
        appState.openDevTool(tool)
        activateMainWindow()
    }
    
    private func openDevToolPopover(_ tool: DevTool) {
        guard tool.isAvailable else { return }
        selectedPopoverTool = tool
        isToolPopoverPresented = true
    }
    
    private func openPopoverToolInMainWindow() {
        guard let selectedPopoverTool else { return }
        isToolPopoverPresented = false
        openDevTool(selectedPopoverTool)
    }
    
    private func openDevToolsMenu() {
        appState.openDevToolsMenu()
        activateMainWindow()
    }
    
    /// Opens the main window.
    private func activateMainWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: "main-window")
    }

    /// Open the SwiftUI `Settings` scene (reliable vs. private `showSettingsWindow:` selector).
    private func openAppSettings() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openSettings()
    }
    
}

// MARK: - Dev Tool Row

struct MenuBarDevToolRow: View {
    let tool: DevTool
    let isSelected: Bool
    let action: () -> Void
    
    @State private var isHovered = false
    
    var body: some View {
        Button(action: {
            guard tool.isAvailable else { return }
            action()
        }) {
            HStack(alignment: .center, spacing: TTSpacing.sm) {
                ZStack {
                    RoundedRectangle(cornerRadius: TTRadius.sm)
                        .fill(iconBackgroundColor)
                        .frame(width: 28, height: 28)
                    
                    Image(systemName: tool.icon)
                        .font(TTFont.labelLarge)
                        .foregroundColor(tool.isAvailable ? .ttPrimary : .ttTextMuted)
                }
                
                VStack(alignment: .leading, spacing: TTSpacing.xxxs) {
                    HStack(spacing: TTSpacing.xs) {
                        Text(tool.menuTitle)
                            .font(TTFont.labelLarge)
                            .foregroundColor(tool.isAvailable ? .ttTextPrimary : .ttTextMuted)
                            .lineLimit(1)
                        
                        TTStatusPill(
                            text: tool.statusText.uppercased(),
                            kind: tool.isAvailable ? .success : .warning
                        )
                    }
                    
                    Text(tool.menuDescription)
                        .font(TTFont.labelSmall)
                        .foregroundColor(.ttTextSecondary)
                        .lineLimit(1)
                }
                
                Spacer(minLength: 4)
                
                Image(systemName: tool.isAvailable ? "chevron.right" : "clock")
                    .font(TTFont.labelSmall)
                    .foregroundColor((isHovered || isSelected) && tool.isAvailable ? .ttPrimary : .ttTextMuted)
            }
            .padding(.horizontal, TTSpacing.md)
            .padding(.vertical, TTSpacing.xs)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(rowBackgroundColor)
            )
        }
        .buttonStyle(.plain)
        .disabled(!tool.isAvailable)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(tool.isAvailable ? "Open \(tool.menuTitle)" : "\(tool.menuTitle) — Coming Soon")
    }
    
    private var iconBackgroundColor: Color {
        if !tool.isAvailable { return Color.ttSurfaceLight.opacity(0.35) }
        return Color.ttPrimary.opacity((isHovered || isSelected) ? 0.2 : 0.12)
    }
    
    private var rowBackgroundColor: Color {
        if isSelected { return Color.ttPrimary.opacity(0.12) }
        return isHovered ? Color.ttSurfaceHover : Color.clear
    }
}

// MARK: - Tool Popover

struct MenuBarToolPopoverContent: View {
    let tool: DevTool
    let onOpenInMainWindow: () -> Void
    let onClose: () -> Void

    @State private var popoverSize: CGSize
    @State private var dragStartSize: CGSize?

    init(
        tool: DevTool,
        onOpenInMainWindow: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.tool = tool
        self.onOpenInMainWindow = onOpenInMainWindow
        self.onClose = onClose
        _popoverSize = State(initialValue: tool.savedMenuBarPopoverSize)
    }
    
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                header
                
                Divider()
                    .overlay(Color.ttBorder)
                
                toolContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: popoverSize.width, height: popoverSize.height)
            .background(Color.ttBackground)

            resizeHandle
        }
        .onChange(of: tool) { _, newTool in
            popoverSize = newTool.savedMenuBarPopoverSize
            dragStartSize = nil
        }
    }
    
    private var header: some View {
        HStack(spacing: TTSpacing.inputPaddingH) {
            ZStack {
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .fill(Color.ttPrimary.opacity(0.16))
                    .frame(width: 32, height: 32)
                
                Image(systemName: tool.icon)
                    .font(.ttIcon(TTIcon.xl))
                    .fontWeight(.semibold)
                    .foregroundColor(.ttPrimary)
            }
            
            VStack(alignment: .leading, spacing: TTSpacing.hairline) {
                Text(tool.menuTitle)
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
                
                Text("Menu Bar Tool")
                    .font(TTFont.labelSmall)
                    .foregroundColor(.ttTextSecondary)
            }
            
            Spacer()
            
            Button(action: onOpenInMainWindow) {
                Image(systemName: "arrow.up.forward.app")
                    .font(TTFont.labelLarge)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("Open in main window")
            
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(TTFont.labelLarge)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, TTSpacing.chromeInsetH)
        .padding(.vertical, TTSpacing.chromeInsetV)
        .background(Color.ttSurface)
    }

    private var resizeHandle: some View {
        ZStack(alignment: .bottomTrailing) {
            Rectangle()
                .fill(Color.clear)
                .frame(width: 34, height: 34)

            Image(systemName: "line.3.horizontal")
                .font(TTFont.labelLarge)
                .foregroundColor(.ttTextTertiary)
                .rotationEffect(.degrees(-45))
                .padding(.trailing, TTSpacing.tight)
                .padding(.bottom, TTSpacing.xxs)
        }
        .contentShape(Rectangle())
        .help("Drag to resize")
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let startSize = dragStartSize ?? popoverSize
                    dragStartSize = startSize
                    popoverSize = tool.clampedMenuBarPopoverSize(
                        CGSize(
                            width: startSize.width + value.translation.width,
                            height: startSize.height + value.translation.height
                        )
                    )
                }
                .onEnded { _ in
                    tool.saveMenuBarPopoverSize(popoverSize)
                    dragStartSize = nil
                }
        )
    }
    
    @ViewBuilder
    private var toolContent: some View {
        switch tool {
        case .json:
            MenuBarJSONToolPopoverView()
        case .qrCode:
            QRCodeToolView()
        case .caseConverter:
            CaseConverterToolView()
        case .jwt:
            JWTToolView()
        case .localhostServers:
            LocalhostServersView()
        case .colorPicker:
            ColorPickerToolView()
        default:
            MenuBarUnavailableToolView(tool: tool)
        }
    }
}

struct MenuBarJSONToolPopoverView: View {
    @State private var viewModel = JSONEditorViewModel()
    @State private var selectedJsonTool: JSONTool = .editor
    @State private var hoveredJsonTool: JSONTool?
    
    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: TTSpacing.inlineGapSmall) {
                    ForEach(JSONTool.allCases) { tool in
                        Button(action: {
                            withAnimation(.easeInOut(duration: 0.12)) {
                                selectedJsonTool = tool
                            }
                        }) {
                            HStack(spacing: TTSpacing.tight) {
                                Image(systemName: tool.icon)
                                    .font(.ttIcon(TTIcon.md))
                    .fontWeight(.semibold)
                                Text(tool.rawValue)
                                    .font(.ttIcon(TTIcon.md))
                    .fontWeight(.medium)
                            }
                            .foregroundColor(
                                selectedJsonTool == tool ? .white :
                                (hoveredJsonTool == tool ? .ttTextSecondary : .ttTextTertiary)
                            )
                            .padding(.horizontal, TTSpacing.md)
                            .padding(.vertical, TTSpacing.xs)
                            .background(
                                Capsule()
                                    .fill(
                                        selectedJsonTool == tool ? Color.ttPrimary.opacity(0.45) :
                                        (hoveredJsonTool == tool ? Color.ttSurface.opacity(0.45) : Color.clear)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .onHover { isHovered in
                            hoveredJsonTool = isHovered ? tool : nil
                        }
                        .help(tool.description)
                    }
                }
                .padding(.horizontal, TTSpacing.md)
                .padding(.vertical, TTSpacing.xs)
            }
            .background(Color.ttSurface)
            
            Divider()
                .overlay(Color.ttBorder)
            
            jsonContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.ttBackground)
    }
    
    @ViewBuilder
    private var jsonContent: some View {
        switch selectedJsonTool {
        case .editor:
            OnlineJsonEditorView(viewModel: viewModel)
        case .query:
            JSONQueryView(jsonString: viewModel.rawJSON)
        case .diff:
            JSONDiffView(initialLeft: viewModel.rawJSON)
        case .convert:
            JSONConvertView(jsonString: viewModel.rawJSON)
        case .graph:
            JSONGraphView(jsonString: viewModel.rawJSON)
        }
    }
}

struct MenuBarUnavailableToolView: View {
    let tool: DevTool
    
    var body: some View {
        VStack(spacing: TTSpacing.md) {
            Image(systemName: tool.icon)
                .font(TTFont.displayLarge)
                .foregroundColor(.ttTextSecondary)
            
            Text(tool.menuTitle)
                .font(TTFont.heading3)
                .foregroundColor(.ttTextPrimary)
            
            Text("This tool is not available yet.")
                .font(TTFont.bodyMedium)
                .foregroundColor(.ttTextSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension DevTool {
    var menuBarPopoverSize: CGSize {
        switch self {
        case .json:
            return CGSize(width: 980, height: 640)
        case .qrCode:
            return CGSize(width: 1_040, height: 640)
        case .caseConverter:
            return CGSize(width: 920, height: 600)
        case .jwt:
            return CGSize(width: 1_020, height: 680)
        case .localhostServers:
            return CGSize(width: 1_040, height: 700)
        case .colorPicker:
            return CGSize(width: 980, height: 700)
        default:
            return CGSize(width: 520, height: 360)
        }
    }

    var minimumMenuBarPopoverSize: CGSize {
        switch self {
        case .json:
            return CGSize(width: 720, height: 480)
        case .qrCode:
            return CGSize(width: 900, height: 560)
        case .caseConverter:
            return CGSize(width: 860, height: 540)
        case .jwt:
            return CGSize(width: 760, height: 520)
        case .localhostServers:
            return CGSize(width: 800, height: 560)
        case .colorPicker:
            return CGSize(width: 760, height: 520)
        default:
            return CGSize(width: 420, height: 300)
        }
    }

    var maximumMenuBarPopoverSize: CGSize {
        CGSize(width: 1_600, height: 1_100)
    }

    var savedMenuBarPopoverSize: CGSize {
        let width = UserDefaults.standard.double(forKey: menuBarPopoverWidthKey)
        let height = UserDefaults.standard.double(forKey: menuBarPopoverHeightKey)

        guard width > 0, height > 0 else {
            return menuBarPopoverSize
        }

        return clampedMenuBarPopoverSize(CGSize(width: width, height: height))
    }

    func clampedMenuBarPopoverSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: min(max(size.width, minimumMenuBarPopoverSize.width), maximumMenuBarPopoverSize.width),
            height: min(max(size.height, minimumMenuBarPopoverSize.height), maximumMenuBarPopoverSize.height)
        )
    }

    func saveMenuBarPopoverSize(_ size: CGSize) {
        let size = clampedMenuBarPopoverSize(size)
        UserDefaults.standard.set(size.width, forKey: menuBarPopoverWidthKey)
        UserDefaults.standard.set(size.height, forKey: menuBarPopoverHeightKey)
    }

    private var menuBarPopoverWidthKey: String {
        "menuBarPopoverSize.\(rawValue).width"
    }

    private var menuBarPopoverHeightKey: String {
        "menuBarPopoverSize.\(rawValue).height"
    }
}

// MARK: - Action Button

struct MenuBarToggleRow: View {
    let icon: String
    let title: String
    let detail: String?
    let isOn: Bool
    var isEnabled: Bool = true
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpacing.sm) {
                Image(systemName: icon)
                    .font(TTFont.bodyMedium)
                    .foregroundColor(isEnabled ? .ttTextPrimary : .ttTextMuted)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: TTSpacing.hairline) {
                    Text(title)
                        .font(TTFont.labelLarge)
                        .foregroundColor(isEnabled ? .ttTextPrimary : .ttTextMuted)
                        .lineLimit(1)

                    if let detail {
                        Text(detail)
                            .font(TTFont.labelSmall)
                            .foregroundColor(.ttTextSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                CompactSwitch(isOn: isOn, isEnabled: isEnabled)
            }
            .frame(minHeight: detail == nil ? 30 : 38)
            .padding(.horizontal, TTSpacing.xxs)
            .padding(.vertical, TTSpacing.inlineGapSmall)
            .background(
                RoundedRectangle(cornerRadius: TTRadius.sm)
                    .fill(isHovered && isEnabled ? Color.ttSurfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

struct CompactSwitch: View {
    let isOn: Bool
    var isEnabled: Bool = true

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(trackColor)
                .frame(width: 34, height: 20)

            Circle()
                .fill(isEnabled ? Color.ttTextPrimary : Color.ttTextTertiary)
                .frame(width: 16, height: 16)
                .shadow(color: .black.opacity(0.25), radius: 1, x: 0, y: 1)
                .padding(.horizontal, TTSpacing.xxxs)
        }
        .animation(.easeInOut(duration: 0.12), value: isOn)
    }

    private var trackColor: Color {
        guard isEnabled else { return Color.ttSurfaceLight.opacity(0.45) }
        return isOn ? Color.ttPrimary : Color.ttSurfaceLight
    }
}

struct MenuBarActionButton: View {
    let icon: String
    let title: String
    let shortcut: String
    var isDestructive: Bool = false
    let action: () -> Void
    
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpacing.sm) {
                Image(systemName: icon)
                    .font(TTFont.bodyMedium)
                    .foregroundColor(isDestructive ? .ttError : .ttTextPrimary)
                    .frame(width: 16)
                
                Text(title)
                    .font(TTFont.bodyMedium)
                    .foregroundColor(isDestructive ? .ttError : .ttTextPrimary)
                
                Spacer()
                
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(TTFont.codeSmall)
                        .foregroundColor(.ttTextTertiary)
                }
            }
            .padding(.horizontal, TTSpacing.md)
            .padding(.vertical, TTSpacing.tight)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovered ? Color.ttSurfaceHover : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
