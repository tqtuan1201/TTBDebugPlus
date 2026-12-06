//
//  ConsoleViewModel.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Manages console log state, filtering, search, and live streaming
//

import SwiftUI

// MARK: - Console ViewModel
@Observable
@MainActor
final class ConsoleViewModel {
    
    // MARK: - State
    var entries: [ConsoleLogEntry] = [] {
        didSet { invalidateFilterCache() }
    }
    var selectedEntry: ConsoleLogEntry? = nil
    /// Bound to the search field. Filtering uses `appliedSearch`, which follows this after
    /// a short pause so a 10 000-entry list is not re-filtered on every keystroke.
    var searchText: String = "" {
        didSet { scheduleSearch() }
    }
    private var appliedSearch: String = "" {
        didSet { invalidateFilterCache() }
    }
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    private func scheduleSearch() {
        searchTask?.cancel()
        let text = searchText
        // Clearing the field applies at once; typing waits 200 ms.
        if text.isEmpty { appliedSearch = ""; return }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.searchText == text else { return }
            self.appliedSearch = text
        }
    }
    var selectedFilter: LogFilter = .all {
        didSet { invalidateFilterCache() }
    }
    var isLiveStreaming: Bool = true
    var sortOrder: SortOrder = .newestFirst {
        didSet { invalidateFilterCache() }
    }
    
    // Stats — cached to avoid redundant O(n) scans
    var totalCount: Int { entries.count }
    var errorCount: Int { _ = cacheRevision; return _cachedErrorCount ?? computeErrorCount() }
    var warningCount: Int { _ = cacheRevision; return _cachedWarningCount ?? computeWarningCount() }
    
    // Cache for filtered entries
    // Caches are filled from inside `body` reads, so they must not be observed: writing an
    // observed property during a view update re-invalidates the view.
    /// Observed stand-in for the unobserved caches below: every cached getter reads it, so a
    /// view that got a cache hit still re-renders when the cache is invalidated.
    private var cacheRevision = 0
    @ObservationIgnored private var _cachedFilteredEntries: [ConsoleLogEntry]?
    @ObservationIgnored private var _cachedErrorCount: Int?
    @ObservationIgnored private var _cachedWarningCount: Int?

    private let maxEntries = 10_000
    @ObservationIgnored private var syncedLogIds: Set<String> = []
    @ObservationIgnored private var syncScopeKey: String?
    
    // MARK: - Filtered entries (cached)
    var filteredEntries: [ConsoleLogEntry] {
        _ = cacheRevision
        if let cached = _cachedFilteredEntries { return cached }
        let result = computeFilteredEntries()
        _cachedFilteredEntries = result
        return result
    }
    
    private func invalidateFilterCache() {
        cacheRevision &+= 1
        _cachedFilteredEntries = nil
        _cachedErrorCount = nil
        _cachedWarningCount = nil
    }
    
    private func computeErrorCount() -> Int {
        let count = entries.count(where: { $0.level == "error" })
        _cachedErrorCount = count
        return count
    }
    
    private func computeWarningCount() -> Int {
        let count = entries.count(where: { $0.level == "warning" })
        _cachedWarningCount = count
        return count
    }
    
    private func computeFilteredEntries() -> [ConsoleLogEntry] {
        var result = entries
        
        // Filter by level
        switch selectedFilter {
        case .all: break
        case .errors: result = result.filter { $0.level == "error" }
        case .warnings: result = result.filter { $0.level == "warning" }
        case .debug: result = result.filter { $0.level == "debug" }
        case .info: result = result.filter { $0.level == "info" }
        }
        
        // Search
        let query = appliedSearch
        if !query.isEmpty {
            result = result.filter {
                $0.message.localizedCaseInsensitiveContains(query) ||
                $0.subsystem.localizedCaseInsensitiveContains(query) ||
                ($0.sourceFile ?? "").localizedCaseInsensitiveContains(query)
            }
        }
        
        // Sort
        switch sortOrder {
        case .newestFirst: result.sort { $0.timestamp > $1.timestamp }
        case .oldestFirst: result.sort { $0.timestamp < $1.timestamp }
        }
        
        return result
    }
    
    // MARK: - Sync from DeviceDataStore (incremental)
    func syncFromDeviceDataStore(_ dataStore: DeviceDataStore) {
        guard isLiveStreaming else { return }

        let scopeKey = dataStore.selectedDeviceId ?? "__all__"
        if syncScopeKey != scopeKey {
            syncScopeKey = scopeKey
            entries.removeAll()
            selectedEntry = nil
            syncedLogIds.removeAll()
        }

        if let device = dataStore.selectedDevice {
            appendNewLogs(device.consoleLogs)
        } else {
            appendNewLogs(dataStore.connectedDevices.flatMap { $0.consoleLogs })
        }
    }

    private func appendNewLogs(_ logs: [ConsoleLine]) {
        let newEntries = logs.compactMap { payload -> ConsoleLogEntry? in
            guard !syncedLogIds.contains(payload.id) else { return nil }
            syncedLogIds.insert(payload.id)
            return ConsoleLogEntry(
                id: payload.id,
                timestamp: payload.timestamp,
                level: payload.level,
                subsystem: payload.subsystem,
                message: payload.message,
                threadId: payload.threadId ?? "0x0000",
                payload: payload.payload,
                sourceFile: payload.sourceFile,
                sourceLine: payload.sourceLine
            )
        }

        guard !newEntries.isEmpty else { return }
        entries.append(contentsOf: newEntries)
        trimEntriesIfNeeded()
    }

    private func trimEntriesIfNeeded() {
        let overflow = entries.count - maxEntries
        guard overflow > 0 else { return }
        let removedIds = entries.prefix(overflow).map(\.id)
        entries.removeFirst(overflow)
        syncedLogIds.subtract(removedIds)
        if let selectedEntry, removedIds.contains(selectedEntry.id) {
            self.selectedEntry = entries.last
        }
    }
    
    
    // MARK: - Actions
    func clearAll() {
        entries.removeAll()
        selectedEntry = nil
        syncedLogIds.removeAll()
        syncScopeKey = nil
    }

    func toggleLiveStreaming(_ dataStore: DeviceDataStore) {
        isLiveStreaming.toggle()
        if isLiveStreaming {
            syncFromDeviceDataStore(dataStore)
        }
    }
}

// MARK: - Supporting Types

struct ConsoleLogEntry: Identifiable {
    let id: String
    let timestamp: TimeInterval
    let level: String
    let subsystem: String
    let message: String
    let threadId: String
    let payload: String?
    let sourceFile: String?
    let sourceLine: Int?
    
    var formattedTime: String {
        let date = Date(timeIntervalSince1970: timestamp / 1000)
        return TTDateFormatter.timeWithMillis.string(from: date)
    }
}

enum LogFilter: String, CaseIterable {
    case all = "All"
    case errors = "Errors"
    case warnings = "Warnings"
    case info = "Info"
    case debug = "Debug"
    
    @MainActor var count: (@MainActor (ConsoleViewModel) -> Int)? {
        switch self {
        case .all: return { $0.totalCount }
        case .errors: return { $0.errorCount }
        case .warnings: return { $0.warningCount }
        default: return nil
        }
    }
}

enum SortOrder {
    case newestFirst, oldestFirst
}
