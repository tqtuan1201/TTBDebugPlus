//
//  TabBarView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-27.
//  Main navigation tab bar with icons — Guide tab moved to sidebar
//  2026-07-10: removed blue selection underline + bottom hairline for flat chrome.
//  2026-07-14: grey out device tabs while debug server is stopped.
//  2026-07-15: Phase 2 — spacing/typography tokens.
//

import SwiftUI

struct TabBarView: View {
    @Environment(AppState.self) var appState
    @Environment(DeviceDataStore.self) var dataStore
    /// The sidebar header already shows the name and version. Repeat them here only while
    /// the sidebar is hidden, so the app name appears once on screen.
    var showsBrand: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            if showsBrand {
                Text(AppBrand.name)
                    .font(TTFont.heading3)
                    .foregroundColor(.ttTextPrimary)
                    .padding(.leading, TTSpacing.tabTitleLeading)
            }

            // Tab Items (excluding Guide — sidebar-only)
            HStack(spacing: 0) {
                ForEach(Array(AppTab.tabBarCases.enumerated()), id: \.element.id) { index, tab in
                    TabItemView(
                        tab: tab,
                        isSelected: appState.selectedTab == tab,
                        shortcutNumber: index + 1
                    ) {
                        withAnimation(.easeInOut(duration: TTAnimation.durationSlow)) {
                            if tab == .devtools {
                                appState.openDevToolsMenu()
                            } else {
                                appState.selectedTab = tab
                            }
                        }
                    }
                }
            }
            .padding(.leading, TTSpacing.tabClusterLeading)

            Spacer()

            if showsBrand {
                toolbarActions
            }
        }
        .padding(.vertical, TTSpacing.chromeInsetV)
        .background(Color.ttBackground)
        // No bottom hairline / no blue selection bar — flat canvas
    }

    private var toolbarActions: some View {
        HStack(spacing: TTSpacing.sm) {
            Text(AppBrand.versionLabel)
                .font(TTFont.codeSmall)
                .foregroundColor(.ttTextTertiary)
                .padding(.horizontal, TTSpacing.badgePaddingH)
                .padding(.vertical, TTSpacing.badgePaddingV)
                .background(
                    Capsule()
                        .fill(Color.ttSurface)
                )
        }
        .padding(.trailing, TTSpacing.lg)
    }
}

// MARK: - Individual Tab Item
struct TabItemView: View {
    let tab: AppTab
    let isSelected: Bool
    var shortcutNumber: Int = 0
    /// True when this tab needs the debug server and the server is currently stopped.
    let action: () -> Void

    private var shortcutKey: KeyEquivalent {
        guard shortcutNumber > 0, shortcutNumber <= 9 else { return "0" }
        return KeyEquivalent(Character("\(shortcutNumber)"))
    }

    private var labelColor: Color {
        return isSelected ? .ttPrimary : .ttTextSecondary
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpacing.tight) {
                Image(systemName: tab.icon)
                    .font(.ttIcon(TTIcon.md))
                    .foregroundColor(labelColor)
                Text(tab.rawValue)
                    .font(TTFont.tabLabel)
                    .foregroundColor(labelColor)

                // Keyboard shortcut hint
                if shortcutNumber > 0 {
                    Text("⌘\(shortcutNumber)")
                        .font(TTFont.badge)
                        .foregroundColor(.ttTextMuted)
                        .padding(.horizontal, TTSpacing.xxs)
                        .padding(.vertical, TTSpacing.hairline)
                        .background(
                            RoundedRectangle(cornerRadius: TTRadius.xs)
                                .fill(Color.ttSurface.opacity(0.6))
                        )
                }
            }
            .padding(.horizontal, TTSpacing.lg)
            .padding(.vertical, TTSpacing.xs)
            .contentShape(Rectangle())
            // Selected state via text/icon color only — no underline
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcutKey, modifiers: .command)
        .help(tab.rawValue)
        .accessibilityLabel(tab.rawValue)
        .accessibilityHint("Open \(tab.rawValue)")
    }
}

#Preview {
    TabBarView()
        .environment(AppState())
        .environment(DeviceDataStore())
        .preferredColorScheme(.dark)
}
