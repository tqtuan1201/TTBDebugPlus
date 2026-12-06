//
//  DevToolsView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-29.
//  Container for Dev Tools — JSON category with sub-tools, extensible for future tools
//

import SwiftUI

struct DevToolsView: View {
    @Environment(AppState.self) var appState
    @State private var selectedTool: DevTool? = nil
    /// Owned by the App so the tab keeps its filters, selection and scroll state when you switch away.
    @Environment(JSONEditorViewModel.self) private var viewModel
    @State private var selectedJsonTool: JSONTool = .editor
    @State private var hoveredJsonTool: JSONTool? = nil

    private enum DefaultsKey {
        static let selectedTool = "devTools.selectedTool"
        static let selectedJsonTool = "devTools.selectedJsonTool"
    }
    
    var body: some View {
        VStack(spacing: 0) {
            if let selectedTool {
                toolDetailHeader(selectedTool)
                
                // Sub-tool header (for JSON category)
                if selectedTool == .json {
                    jsonSubToolHeader
                }
                
                // Content — fills all remaining space
                switch selectedTool {
                case .json:
                    jsonContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .templateLibrary:
                    TemplateLibraryView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .qrCode:
                    QRCodeToolView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .caseConverter:
                    CaseConverterToolView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .jwt:
                    JWTToolView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .localhostServers:
                    LocalhostServersView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .colorPicker:
                    ColorPickerToolView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                default:
                    comingSoonView(selectedTool)
                }
            } else {
                devToolsMenu
            }
        }
        .background(Color.ttBackground)
        .frame(minWidth: 600, minHeight: 400)
        .onAppear {
            restoreDevToolsState()
            openMenuIfRequested()
            loadPayloadIfNeeded()
            openRequestedToolIfNeeded()
        }
        .onChange(of: selectedTool) { _, newValue in
            saveSelectedTool(newValue)
        }
        .onChange(of: selectedJsonTool) { _, newValue in
            UserDefaults.standard.set(newValue.rawValue, forKey: DefaultsKey.selectedJsonTool)
        }
        .onChange(of: appState.jsonEditorPayload) { _, _ in
            loadPayloadIfNeeded()
        }
        .onChange(of: appState.devToolsMenuRequestID) { _, _ in
            openMenuIfRequested()
        }
        .onChange(of: appState.devToolsToolRequestID) { _, _ in
            openRequestedToolIfNeeded()
        }
        .alert("File Operation Failed", isPresented: Binding(
            get: { viewModel.fileErrorMessage != nil },
            set: { if !$0 { viewModel.fileErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { viewModel.fileErrorMessage = nil }
        } message: {
            Text(viewModel.fileErrorMessage ?? "")
        }
    }
    
    // MARK: - Dev Tools Menu
    private var devToolsMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: TTSpacing.xs) {
                Text("Dev Tools")
                    .font(TTFont.heading1)
                    .foregroundColor(.ttTextPrimary)
                
                Text("Select a utility to inspect, transform, or debug development payloads.")
                    .font(TTFont.bodyMedium)
                    .foregroundColor(.ttTextSecondary)
            }
            .padding(.horizontal, TTSpacing.xxl)
            .padding(.top, TTSpacing.xxl)
            .padding(.bottom, TTSpacing.xl)
            
            ScrollView {
                LazyVGrid(
                    columns: [
                        GridItem(.adaptive(minimum: 220, maximum: 280), spacing: TTIcon.xl, alignment: .top)
                    ],
                    alignment: .leading,
                    spacing: TTIcon.xl
                ) {
                    ForEach(DevTool.allCases) { tool in
                        devToolCard(tool)
                    }
                }
                .padding(.horizontal, TTSpacing.xxl)
                .padding(.bottom, TTSpacing.xxl)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    
    private func devToolCard(_ tool: DevTool) -> some View {
        Button(action: {
            guard tool.isAvailable else { return }
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedTool = tool
                if tool == .json {
                    selectedJsonTool = .editor
                }
            }
        }) {
            VStack(alignment: .leading, spacing: TTIcon.xl) {
                HStack(alignment: .top, spacing: TTSpacing.md) {
                    ZStack {
                        RoundedRectangle(cornerRadius: TTRadius.md)
                            .fill(tool.isAvailable ? Color.ttPrimary.opacity(0.18) : Color.ttSurfaceLight.opacity(0.35))
                            .frame(width: TTSpacing.toolIconTile, height: TTSpacing.toolIconTile)
                        
                        Image(systemName: tool.icon)
                            .font(.ttIcon(TTIcon.xxxl))
                            .fontWeight(.semibold)
                            .foregroundColor(tool.isAvailable ? .ttPrimaryLight : .ttTextMuted)
                    }
                    
                    VStack(alignment: .leading, spacing: TTSpacing.tight) {
                        Text(tool.menuTitle)
                            .font(TTFont.heading3)
                            .foregroundColor(tool.isAvailable ? .ttTextPrimary : .ttTextMuted)
                            .lineLimit(1)
                        
                        TTStatusPill(
                            text: tool.statusText,
                            kind: tool.isAvailable ? .success : .warning
                        )
                    }
                    
                    Spacer(minLength: 0)
                }
                
                Text(tool.menuDescription)
                    .font(TTFont.bodySmall)
                    .foregroundColor(tool.isAvailable ? .ttTextSecondary : .ttTextTertiary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                
                if tool == .json {
                    HStack(spacing: TTSpacing.tight) {
                        ForEach(JSONTool.allCases) { jsonTool in
                            Image(systemName: jsonTool.icon)
                                .font(.ttIcon(TTIcon.sm))
                                .fontWeight(.medium)
                                .foregroundColor(.ttTextTertiary)
                            .help(jsonTool.rawValue)
                        }
                    }
                } else if tool == .qrCode {
                    HStack(spacing: TTSpacing.tight) {
                        Image(systemName: "square.and.arrow.down")
                        Image(systemName: "doc.on.clipboard")
                        Image(systemName: AppIcon.qrCode)
                    }
                    .font(.ttIcon(TTIcon.sm))
                                .fontWeight(.medium)
                    .foregroundColor(.ttTextTertiary)
                } else if tool == .caseConverter {
                    HStack(spacing: TTSpacing.tight) {
                        Image(systemName: "textformat.size")
                        Image(systemName: "a.square")
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .font(.ttIcon(TTIcon.sm))
                                .fontWeight(.medium)
                    .foregroundColor(.ttTextTertiary)
                }
                
                Spacer(minLength: 0)
            }
            .padding(TTSpacing.lg)
            .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: TTRadius.md)
                    .fill(Color.ttSurface.opacity(tool.isAvailable ? 0.48 : 0.22))
                    .overlay(
                        RoundedRectangle(cornerRadius: TTRadius.md)
                            .stroke(tool.isAvailable ? Color.ttBorder.opacity(0.35) : Color.ttBorder.opacity(0.16), lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: TTRadius.md))
        }
        .buttonStyle(.plain)
        .disabled(!tool.isAvailable)
        .help(tool.isAvailable ? "Open \(tool.menuTitle)" : "\(tool.menuTitle) — Coming Soon")
    }
    
    // MARK: - Tool Header (Category Tabs)
    private func toolDetailHeader(_ currentTool: DevTool) -> some View {
        HStack(spacing: 0) {
            Button(action: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectedTool = nil
                }
            }) {
                HStack(spacing: TTSpacing.xs) {
                    Image(systemName: "chevron.left")
                        .font(.ttIcon(TTIcon.md))
                        .fontWeight(.semibold)
                    Text("Dev Tools")
                        .font(TTFont.tabLabel)
                }
                .foregroundColor(.ttTextSecondary)
                .padding(.horizontal, TTSpacing.md)
                .padding(.vertical, TTSpacing.sm)
            }
            .buttonStyle(.plain)
            .help("Back to Dev Tools menu")
            
            Rectangle()
                .fill(Color.ttBorder.opacity(0.25))
                .frame(width: 1, height: TTIcon.xxxl)
                .padding(.horizontal, TTSpacing.xxs)
            
            // Scrolls sideways when the window is too narrow for every tool tab.
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: TTSpacing.xxxs) {
                ForEach(DevTool.allCases) { tool in
                    Button(action: {
                        if tool.isAvailable {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                selectedTool = tool
                            }
                        }
                    }) {
                        HStack(spacing: TTSpacing.tight) {
                            Image(systemName: tool.icon)
                                .font(.ttIcon(TTIcon.md))
                            Text(tool.rawValue)
                                .font(TTFont.tabLabel)
                        }
                        .foregroundColor(
                            !tool.isAvailable ? .ttTextMuted :
                            (currentTool == tool ? .ttPrimary : .ttTextSecondary)
                        )
                        .padding(.horizontal, TTSpacing.chromeInsetH)
                        .padding(.vertical, TTSpacing.sm)
                        .overlay(
                            Rectangle()
                                .fill(currentTool == tool ? Color.ttPrimary : Color.clear)
                                .frame(height: 2),
                            alignment: .bottom
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!tool.isAvailable)
                    .help(tool.isAvailable ? tool.rawValue : "\(tool.rawValue) — Coming Soon")
                }
            }
            }
            .layoutPriority(-1)

            Spacer()

            // Save current JSON payload as a reusable template.
            if currentTool == .json, !viewModel.rawJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: {
                    appState.requestSaveAsTemplate(
                        json: viewModel.rawJSON,
                        source: viewModel.sourceLabel ?? "JSON Editor"
                    )
                }) {
                    HStack(spacing: TTSpacing.tight) {
                        Image(systemName: AppIcon.saveTemplate)
                            .font(.ttIcon(TTIcon.md))
                        Text("Save as Template")
                            .font(TTFont.tabLabel)
                    }
                    .foregroundColor(.ttPrimary)
                    .padding(.horizontal, TTSpacing.inputPaddingH)
                    .padding(.vertical, TTSpacing.xs)
                }
                .buttonStyle(.plain)
                .help("Save this JSON to the Template Library")
            }
        }
        .padding(.horizontal, TTSpacing.sm)
        .padding(.vertical, TTSpacing.xxs)
        .background(Color.ttSurface.opacity(0.2))
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.2)).frame(height: 1),
            alignment: .bottom
        )
    }
    
    // MARK: - JSON Sub-Tool Header
    private var jsonSubToolHeader: some View {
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
                                .font(.ttIcon(TTIcon.sm))
                            Text(tool.rawValue)
                                .font(TTFont.labelMedium)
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
                                    selectedJsonTool == tool ? Color.ttPrimary.opacity(0.4) :
                                    (hoveredJsonTool == tool ? Color.ttSurface.opacity(0.4) : Color.clear)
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
            .padding(.vertical, TTSpacing.tight)
        }
        .frame(minHeight: TTSpacing.statusBarHeight)
        .background(Color.ttSurface.opacity(0.08))
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.12)).frame(height: 1),
            alignment: .bottom
        )
    }
    
    // MARK: - JSON Content (routed by JSONTool)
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
    
    // MARK: - Coming Soon
    private func comingSoonView(_ tool: DevTool) -> some View {
        VStack(spacing: TTSpacing.lg) {
            Spacer()
            
            ZStack {
                Circle()
                    .fill(Color.ttSurface.opacity(0.5))
                    .frame(width: TTSpacing.emptyStateIcon, height: TTSpacing.emptyStateIcon)
                Image(systemName: tool.icon)
                    .font(TTFont.displayLarge)
                    .foregroundColor(.ttTextMuted)
            }
            
            Text(tool.rawValue)
                .font(TTFont.heading2)
                .foregroundColor(.ttTextPrimary)
            
            Text("Coming Soon")
                .font(TTFont.bodyMedium)
                .foregroundColor(.ttTextTertiary)
                .padding(.horizontal, TTSpacing.chromeInsetH)
                .padding(.vertical, TTSpacing.tight)
                .background(
                    Capsule()
                        .fill(Color.ttSurface.opacity(0.5))
                        .overlay(
                            Capsule()
                                .stroke(Color.ttBorder.opacity(0.2), lineWidth: 0.5)
                        )
                )
            
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Payload Loading
    private func loadPayloadIfNeeded() {
        if let payload = appState.jsonEditorPayload {
            viewModel.loadJSON(payload.json, source: payload.sourceLabel)
            selectedTool = .json
            selectedJsonTool = .editor
            appState.jsonEditorPayload = nil
        }
    }
    
    private func openMenuIfRequested() {
        guard appState.pendingDevToolsMenu else { return }
        selectedTool = nil
        selectedJsonTool = .editor
        appState.pendingDevToolsMenu = false
    }

    private func openRequestedToolIfNeeded() {
        guard let tool = appState.requestedDevTool else { return }
        selectedTool = tool.isAvailable ? tool : nil
        if tool == .json {
            selectedJsonTool = .editor
        }
        appState.requestedDevTool = nil
    }

    private func restoreDevToolsState() {
        if let rawTool = UserDefaults.standard.string(forKey: DefaultsKey.selectedTool),
           let tool = DevTool(rawValue: rawTool),
           tool.isAvailable {
            selectedTool = tool
        }

        if let rawJsonTool = UserDefaults.standard.string(forKey: DefaultsKey.selectedJsonTool),
           let jsonTool = JSONTool(rawValue: rawJsonTool) {
            selectedJsonTool = jsonTool
        }
    }

    private func saveSelectedTool(_ tool: DevTool?) {
        guard let tool else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.selectedTool)
            return
        }
        UserDefaults.standard.set(tool.rawValue, forKey: DefaultsKey.selectedTool)
    }
}

#Preview {
    DevToolsView()
        .environment(JSONEditorViewModel())
        .environment(LocalhostServersViewModel())
        .environment(AppState())
        .frame(width: 1100, height: 700)
        .preferredColorScheme(.dark)
}
