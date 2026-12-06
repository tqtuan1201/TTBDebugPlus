//
//  ConsoleView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Console log viewer matching design4.png with live data, filtering, JSON payloads
//

import SwiftUI

struct ConsoleView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore
    /// Owned by the App so the tab keeps its filters, selection and scroll state when you switch away.
    @Environment(ConsoleViewModel.self) private var viewModel
    @State private var showDetail: Bool = true
    
    var body: some View {
        HSplitView {
            // MARK: - Log Table (Left)
            VStack(spacing: 0) {
                consoleFilterBar
                columnHeaders
                logTable
            }
            .frame(minWidth: 500)
            .background(Color.ttBackground)
            
            // MARK: - Entry Detail (Right)
            if showDetail, let entry = viewModel.selectedEntry {
                EntryDetailPanel(
                    entry: entry,
                    onClose: { showDetail = false },
                    onOpenInEditor: { json, source in
                        appState.openInJSONEditor(json: json, source: source)
                    }
                )
                    .frame(minWidth: 350, idealWidth: 420)
            }
        }
        .onAppear {
            viewModel.syncFromDeviceDataStore(dataStore)
        }
        .onChange(of: dataStore.totalConsoleLogs) {
            viewModel.syncFromDeviceDataStore(dataStore)
        }
        .onChange(of: dataStore.selectedDeviceId) {
            viewModel.syncFromDeviceDataStore(dataStore)
        }
        // Keyboard navigation (needs focus, or the key presses never arrive)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { selectPrevious(); return .handled }
        .onKeyPress(.downArrow) { selectNext(); return .handled }
        .onKeyPress(.escape) { showDetail = false; return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Console Log Viewer")
    }
    
    // MARK: - Keyboard Selection
    private func selectNext() {
        let entries = viewModel.filteredEntries
        guard !entries.isEmpty else { return }
        if let current = viewModel.selectedEntry,
           let idx = entries.firstIndex(where: { $0.id == current.id }) {
            let nextIdx = min(idx + 1, entries.count - 1)
            viewModel.selectedEntry = entries[nextIdx]
        } else {
            viewModel.selectedEntry = entries.first
        }
        showDetail = true
    }
    
    private func selectPrevious() {
        let entries = viewModel.filteredEntries
        guard !entries.isEmpty else { return }
        if let current = viewModel.selectedEntry,
           let idx = entries.firstIndex(where: { $0.id == current.id }) {
            let prevIdx = max(idx - 1, 0)
            viewModel.selectedEntry = entries[prevIdx]
        } else {
            viewModel.selectedEntry = entries.first
        }
        showDetail = true
    }

    
    // MARK: - Filter Bar
    private var consoleFilterBar: some View {
        HStack(spacing: TTSpacing.md) {
            // Filter pills
            HStack(spacing: TTSpacing.xxxs) {
                ForEach([LogFilter.all, .errors, .warnings, .debug], id: \.self) { filter in
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            viewModel.selectedFilter = filter
                        }
                    }) {
                        HStack(spacing: TTSpacing.xxs) {
                            Text(filter.rawValue)
                            if filter == .all && viewModel.totalCount > 0 {
                                Text("\(viewModel.totalCount)")
                                    .font(TTFont.badge)
                                    .padding(.horizontal, TTSpacing.tight)
                                    .padding(.vertical, TTSpacing.hairline)
                                    .background(Capsule().fill(Color.ttPrimary.opacity(0.3)))
                            }
                            if filter == .errors && viewModel.errorCount > 0 {
                                Text("\(viewModel.errorCount)")
                                    .font(TTFont.badge)
                                    .padding(.horizontal, TTSpacing.tight)
                                    .padding(.vertical, TTSpacing.hairline)
                                    .background(Capsule().fill(Color.ttError.opacity(0.3)))
                            }
                        }
                        .font(TTFont.labelMedium)
                        .foregroundColor(viewModel.selectedFilter == filter ? .ttTextOnAccent : .ttTextSecondary)
                        .padding(.horizontal, TTSpacing.md)
                        .padding(.vertical, TTSpacing.tight)
                        .background(
                            Capsule()
                                .fill(viewModel.selectedFilter == filter ? Color.ttPrimary : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            
            // Search field
            HStack(spacing: TTSpacing.sm) {
                Image(systemName: "magnifyingglass")
                    .font(.ttIcon(TTIcon.lg))
                    .foregroundColor(.ttTextTertiary)
                
                TextField("Filter logs...", text: Bindable(viewModel).searchText)
                    .textFieldStyle(.plain)
                    .font(TTFont.bodyMedium)
                    .foregroundColor(.ttTextPrimary)
                
                if !viewModel.searchText.isEmpty {
                    Button(action: { viewModel.searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ttIcon(TTIcon.lg))
                            .foregroundColor(.ttTextTertiary)
                    }
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, TTSpacing.md)
            .padding(.vertical, TTSpacing.xs)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.ttSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.ttBorder, lineWidth: 1)
                    )
            )
            .frame(maxWidth: 300)
            
            Spacer()
            
            // Result count
            Text("\(viewModel.filteredEntries.count) entries")
                .font(TTFont.labelSmall)
                .foregroundColor(.ttTextTertiary)
            
            // Live streaming indicator
            Button(action: { viewModel.toggleLiveStreaming(dataStore) }) {
                StatusBadge(
                    text: viewModel.isLiveStreaming ? "LIVE" : "PAUSED",
                    color: viewModel.isLiveStreaming ? .ttSuccess : .ttWarning,
                    style: .dot
                )
            }
            .buttonStyle(.plain)
            
            // Clear
            Button(action: {
                viewModel.clearAll()
                dataStore.clearConsoleLogs()
            }) {
                HStack(spacing: TTSpacing.xxs) {
                    Image(systemName: "trash")
                        .font(.ttIcon(TTIcon.md))
                    Text("Clear")
                        .font(TTFont.labelSmall)
                }
                .foregroundColor(.ttTextSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, TTSpacing.lg)
        .padding(.vertical, TTSpacing.inputPaddingH)
        .background(Color.ttBackground)
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.3)).frame(height: 1),
            alignment: .bottom
        )
    }
    
    // MARK: - Column Headers
    private var columnHeaders: some View {
        HStack(spacing: 0) {
            Text("TYPE")
                .frame(width: 40, alignment: .leading)
            Text("TIMESTAMP")
                .frame(width: 110, alignment: .leading)
            Text("SUBSYSTEM")
                .frame(width: 160, alignment: .leading)
            Text("MESSAGE")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(TTFont.sidebarHeader)
        .foregroundColor(.ttTextTertiary)
        .tracking(0.8)
        .padding(.horizontal, TTSpacing.lg)
        .padding(.vertical, TTSpacing.sm)
        .background(Color.ttSurface.opacity(0.3))
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.3)).frame(height: 1),
            alignment: .bottom
        )
    }
    
    // MARK: - Log Table
    private var logTable: some View {
        Group {
            if viewModel.filteredEntries.isEmpty {
                EmptyStateView(
                    icon: "terminal",
                    title: "No Console Logs",
                    subtitle: viewModel.entries.isEmpty
                        ? "Console logs from the connected device will appear here.\nUse TTBPrint() or TTDebugBridge.log() in your app."
                        : "No logs match the current filter."
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(viewModel.filteredEntries) { entry in
                                ConsoleEntryRowView(
                                    entry: entry,
                                    isSelected: viewModel.selectedEntry?.id == entry.id,
                                    searchText: viewModel.searchText
                                )
                                .id(entry.id)
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        viewModel.selectedEntry = entry
                                        showDetail = true
                                    }
                                }
                                .contextMenu {
                                    Button(action: {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(entry.message, forType: .string)
                                    }) {
                                        Label("Copy Message", systemImage: "doc.on.doc")
                                    }
                                    
                                    Button(action: {
                                        let full = "[\(entry.formattedTime)] [\(entry.level.uppercased())] [\(entry.subsystem)] \(entry.message)"
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(full, forType: .string)
                                    }) {
                                        Label("Copy Full Entry", systemImage: "doc.on.clipboard")
                                    }
                                    
                                    if let payload = entry.payload, !payload.isEmpty {
                                        Button(action: {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(payload, forType: .string)
                                        }) {
                                            Label("Copy JSON Payload", systemImage: AppIcon.json)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // Follow the newest line. The list is newest-first by default, so the newest
                    // line is at the top; keyed on the last appended id because the count stops
                    // changing once the 10 000-line cap is reached.
                    .onChange(of: viewModel.entries.last?.id) {
                        guard viewModel.isLiveStreaming, viewModel.selectedEntry == nil || !showDetail else { return }
                        let rows = viewModel.filteredEntries
                        let newest = viewModel.sortOrder == .newestFirst ? rows.first : rows.last
                        guard let newest else { return }
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(newest.id, anchor: viewModel.sortOrder == .newestFirst ? .top : .bottom)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Console Entry Row
struct ConsoleEntryRowView: View {
    let entry: ConsoleLogEntry
    var isSelected: Bool = false
    var searchText: String = ""
    
    var body: some View {
        HStack(spacing: 0) {
            // Type icon
            LogLevelBadge(level: entry.level)
                .frame(width: 40, alignment: .leading)
            
            // Timestamp
            Text(entry.formattedTime)
                .font(TTFont.timestamp)
                .foregroundColor(.ttTextSecondary)
                .frame(width: 110, alignment: .leading)
            
            // Subsystem
            Text(entry.subsystem)
                .font(TTFont.codeMedium)
                .foregroundColor(.ttPrimaryLight)
                .fontWeight(.semibold)
                .frame(width: 160, alignment: .leading)
                .lineLimit(1)
            
            // Message (highlight search matches)
            messageText
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(2)
        }
        .padding(.horizontal, TTSpacing.lg)
        .padding(.vertical, TTSpacing.sm)
        .background(rowBackground)
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.15)).frame(height: 1),
            alignment: .bottom
        )
        .contentShape(Rectangle())
    }
    
    private var rowBackground: Color {
        if isSelected { return Color.ttPrimary.opacity(0.12) }
        switch entry.level {
        case "error": return Color.ttError.opacity(0.04)
        case "warning": return Color.ttWarning.opacity(0.03)
        default: return Color.clear
        }
    }
    
    @ViewBuilder
    private var messageText: some View {
        if !searchText.isEmpty, entry.message.localizedCaseInsensitiveContains(searchText) {
            highlightedMessage
        } else {
            Text(entry.message)
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextPrimary)
        }
    }
    
    private var highlightedMessage: some View {
        let msg = entry.message
        let search = searchText.lowercased()
        var result = Text("")
        var currentIndex = msg.startIndex
        
        while let range = msg[currentIndex...].range(of: search, options: .caseInsensitive) {
            // Text before match
            if currentIndex < range.lowerBound {
                result = result + Text(msg[currentIndex..<range.lowerBound])
                    .font(TTFont.bodySmall)
                    .foregroundColor(.ttTextPrimary)
            }
            // Matched text
            result = result + Text(msg[range])
                .font(TTFont.bodySmall)
                .foregroundColor(.ttWarning)
                .bold()
                .underline()
            
            currentIndex = range.upperBound
        }
        
        // Remaining text
        if currentIndex < msg.endIndex {
            result = result + Text(msg[currentIndex...])
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextPrimary)
        }
        
        return result
    }
}

// MARK: - Entry Detail Panel
struct EntryDetailPanel: View {
    let entry: ConsoleLogEntry
    var onClose: () -> Void = {}
    var onOpenInEditor: ((String, String) -> Void)? = nil
    @State private var isCopied: Bool = false
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpacing.xl) {
                // Header
                HStack {
                    Text("Entry Details")
                        .font(TTFont.heading3)
                        .foregroundColor(.ttTextPrimary)
                    
                    Spacer()
                    
                    Button(action: copyEntry) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.ttIcon(TTIcon.lg))
                            .foregroundColor(isCopied ? .ttSuccess : .ttTextSecondary)
                    }
                    .help("Copy entry")
                    .accessibilityLabel("Copy entry")
                    .buttonStyle(.ttGhost)
                    
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.ttIcon(TTIcon.lg))
                    }
                    .help("Close details")
                    .accessibilityLabel("Close details")
                    .buttonStyle(.ttGhost)
                }
                
                // Metadata
                CardView(title: "METADATA") {
                    VStack(spacing: TTSpacing.inputPaddingH) {
                        metadataRow(label: "SUBSYSTEM", value: entry.subsystem)
                        metadataRow(label: "THREAD ID", value: entry.threadId)
                        metadataRow(label: "TIMESTAMP", value: entry.formattedTime)
                        HStack {
                            Text("LEVEL")
                                .font(TTFont.labelSmall)
                                .foregroundColor(.ttTextTertiary)
                                .frame(width: 100, alignment: .leading)
                            Spacer()
                            StatusBadge(text: entry.level.uppercased(), color: Color.forLogLevel(entry.level))
                        }
                    }
                }
                
                // Payload JSON
                if let payload = entry.payload, !payload.isEmpty {
                    VStack(alignment: .leading, spacing: TTSpacing.sm) {
                        HStack {
                            Text("PAYLOAD CONTENT")
                                .font(TTFont.sidebarHeader)
                                .foregroundColor(.ttTextSecondary)
                                .tracking(0.8)
                            Spacer()
                            Text("(application/json)")
                                .font(TTFont.labelSmall)
                                .foregroundColor(.ttTextTertiary)
                        }
                        
                        OnlineJsonViewerView(
                            jsonString: payload,
                            showToolbar: true,
                            initialMode: "tree",
                            onOpenInEditor: { json in
                                onOpenInEditor?(json, "Console Log Payload — \(entry.level.uppercased())")
                            }
                        )
                        .frame(minHeight: 200, idealHeight: 300)
                    }
                }
                
                // Origin Source
                if let sourceFile = entry.sourceFile {
                    CardView(title: "ORIGIN SOURCE") {
                        VStack(alignment: .leading, spacing: TTSpacing.xs) {
                            HStack(spacing: TTSpacing.xs) {
                                Image(systemName: "chevron.right")
                                    .font(.ttIcon(TTIcon.xxs))
                                    .foregroundColor(.ttPrimary)
                                Text("\(sourceFile):\(entry.sourceLine ?? 0)")
                                    .font(TTFont.codeMedium)
                                    .foregroundColor(.ttPrimary)
                            }
                        }
                    }
                }
                
                // Full message
                CardView(title: "FULL MESSAGE") {
                    Text(entry.message)
                        .font(TTFont.codeMedium)
                        .foregroundColor(.ttTextPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                
                Spacer()
            }
            .padding(TTSpacing.lg)
        }
        .background(Color.ttBackground)
        .overlay(
            Rectangle().fill(Color.ttBorder.opacity(0.3)).frame(width: 1),
            alignment: .leading
        )
    }
    
    private func metadataRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(TTFont.labelSmall)
                .foregroundColor(.ttTextTertiary)
                .frame(width: 100, alignment: .leading)
            Spacer()
            Text(value)
                .font(TTFont.codeMedium)
                .foregroundColor(.ttTextPrimary)
                .textSelection(.enabled)
        }
    }
    
    private func copyEntry() {
        let text = """
        [\(entry.level.uppercased())] \(entry.formattedTime) [\(entry.subsystem)]
        \(entry.message)
        \(entry.payload ?? "")
        """
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        isCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { isCopied = false }
    }
}

#Preview {
    ConsoleView()
        .environment(ConsoleViewModel())
        .environment(AppState())
        .environment(DeviceDataStore())
        .frame(width: 1100, height: 700)
        .preferredColorScheme(.dark)
}
