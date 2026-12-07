//
//  JSONViewControls.swift
//  TTBDebugPlus
//
//  Toolbar controls for the JSON editor (F1.7 / F1.8, option A, 2026-12-07):
//  an "Aa" button with a font-size popover, and a 3-button pane-layout group.
//

import SwiftUI

// MARK: - Font size ("Aa" + popover)

struct JSONFontSizeControl: View {
    @Binding var fontSize: Int
    @State private var isPresented = false

    /// The stored value is not trusted (defaults can hold anything); show what the web view renders.
    private var shown: Int { JSONViewFontSize.clamped(fontSize) }

    var body: some View {
        Button { isPresented.toggle() } label: {
            Text("Aa")
                .font(TTFont.labelLarge)
                .foregroundColor(isPresented ? .ttPrimary : .ttTextSecondary)
        }
        .buttonStyle(.ttGhost)
        .help("Font size — \(shown) px (⌘= / ⌘− / ⌘0)")
        .accessibilityLabel("Font size")
        .accessibilityValue("\(shown) points")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) { JSONFontSizePanel(fontSize: $fontSize) }
    }
}

// MARK: - Font size panel (popover body)

struct JSONFontSizePanel: View {
    @Binding var fontSize: Int

    private var shown: Int { JSONViewFontSize.clamped(fontSize) }

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpacing.md) {
            HStack {
                Text("Font size")
                    .font(TTFont.labelLarge)
                    .foregroundColor(.ttTextPrimary)
                Spacer()
                Text("⌘= / ⌘− / ⌘0")
                    .font(TTFont.codeSmall)
                    .foregroundColor(.ttTextTertiary)
            }

            HStack(spacing: TTSpacing.sm) {
                stepButton("minus", help: "Smaller", by: -1, disabled: shown <= JSONViewFontSize.range.lowerBound)
                Slider(
                    value: Binding(
                        get: { Double(shown) },
                        set: { fontSize = JSONViewFontSize.clamped(Int($0.rounded())) }
                    ),
                    in: Double(JSONViewFontSize.range.lowerBound)...Double(JSONViewFontSize.range.upperBound),
                    step: 1
                )
                .accessibilityLabel("Font size")
                stepButton("plus", help: "Larger", by: 1, disabled: shown >= JSONViewFontSize.range.upperBound)
                Text("\(shown) px")
                    .font(TTFont.codeMedium)
                    .foregroundColor(.ttTextPrimary)
                    .frame(minWidth: 44, alignment: .trailing)
            }

            HStack {
                Text("\(JSONViewFontSize.range.lowerBound)")
                    .font(TTFont.codeSmall)
                    .foregroundColor(.ttTextTertiary)
                Spacer()
                Button("Reset (\(JSONViewFontSize.defaultValue))") {
                    fontSize = JSONViewFontSize.defaultValue
                }
                .buttonStyle(.ttGhost)
                .disabled(shown == JSONViewFontSize.defaultValue)
                Spacer()
                Text("\(JSONViewFontSize.range.upperBound)")
                    .font(TTFont.codeSmall)
                    .foregroundColor(.ttTextTertiary)
            }
        }
        .padding(TTSpacing.lg)
        .frame(width: 300)
    }

    private func stepButton(_ symbol: String, help: String, by delta: Int, disabled: Bool) -> some View {
        Button { fontSize = JSONViewFontSize.step(shown, by: delta) } label: {
            Image(systemName: symbol).font(.ttIcon(TTIcon.sm))
        }
        .buttonStyle(.ttGhost)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Pane layout (Split / Code only / Tree only)

struct JSONPaneLayoutPicker: View {
    @Binding var layout: JSONPaneLayout

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(JSONPaneLayout.allCases.enumerated()), id: \.element) { index, option in
                Button { layout = option } label: {
                    Image(systemName: option.symbol)
                        .font(.ttIcon(TTIcon.sm))
                        .foregroundColor(layout == option ? .white : .ttTextSecondary)
                        .frame(width: TTSpacing.controlHit, height: TTSpacing.xxl - TTSpacing.xxxs)
                        .background(layout == option ? Color.ttPrimary : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(option.title) (⌥⌘\(index + 1))")
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(layout == option ? .isSelected : [])
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.ttBorder.opacity(0.5)))
    }
}
