//
//  JSONViewPreferences.swift
//  TTBDebugPlus
//
//  F1.7 / F1.8 (DT-JSON-002): font size and pane layout of the JSON views.
//  Swift owns these values; the web editor only displays them
//  (`TTBridge.setFontSize` / `TTBridge.setLayout`).
//

import Foundation

// MARK: - Font size

public enum JSONViewFontSize {
    /// UserDefaults key, shared by the Editor and every read-only viewer (D9-A).
    public static let defaultsKey = "devTools.jsonEditor.fontSize"
    public static let range: ClosedRange<Int> = 10...24
    public static let defaultValue = 14

    /// Clamps any stored or requested value into `range`; 0 / missing → default.
    public static func clamped(_ value: Int) -> Int {
        guard value != 0 else { return defaultValue }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    public static func step(_ value: Int, by delta: Int) -> Int {
        clamped(clamped(value) + delta)
    }
}

// MARK: - Layout

/// Which panes the full editor shows. Both panes can never be hidden at once.
public enum JSONPaneLayout: String, CaseIterable, Identifiable, Sendable {
    case split
    case codeOnly = "left"
    case treeOnly = "right"

    public static let defaultsKey = "devTools.jsonEditor.layout"

    public var id: String { rawValue }

    /// Unknown or missing stored value → split.
    public init(stored: String?) {
        self = stored.flatMap(JSONPaneLayout.init(rawValue:)) ?? .split
    }

    public var title: String {
        switch self {
        case .split: return "Split"
        case .codeOnly: return "Code only"
        case .treeOnly: return "Tree only"
        }
    }

    public var symbol: String {
        switch self {
        case .split: return "rectangle.split.2x1"
        case .codeOnly: return "rectangle.lefthalf.filled"
        case .treeOnly: return "rectangle.righthalf.filled"
        }
    }

    public var showsCode: Bool { self != .treeOnly }
}
