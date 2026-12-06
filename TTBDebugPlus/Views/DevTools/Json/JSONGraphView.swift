//
//  JSONGraphView.swift
//  TTBDebugPlus
//
//  Created by TuanTruong on 2026-03-29.
//  Interactive graph visualization: pannable/zoomable canvas with JSON nodes & edges
//

import SwiftUI

struct JSONGraphView: View {
    let jsonString: String
    
    @State private var layout: GraphLayout = .empty
    @State private var isLoading: Bool = true
    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero
    /// Scale when the current pinch began. The gesture's value is relative to that, not to the last frame.
    @State private var magnifyBase: CGFloat?
    @State private var collapsedNodeIds: Set<String> = []
    @State private var selectedNodeId: String? = nil
    @State private var hoveredNodeId: String? = nil
    @State private var canvasSize: CGSize = .zero

    private enum DefaultsKey {
        static let scale = "devTools.jsonGraph.scale"
        static let offsetWidth = "devTools.jsonGraph.offsetWidth"
        static let offsetHeight = "devTools.jsonGraph.offsetHeight"
        static let collapsedNodeIds = "devTools.jsonGraph.collapsedNodeIds"
        static let selectedNodeId = "devTools.jsonGraph.selectedNodeId"
    }
    
    // Zoom limits
    private let minScale: CGFloat = 0.15
    private let maxScale: CGFloat = 2.5
    
    var body: some View {
        ZStack {
            // Background with subtle grid
            Color.ttBackground
                .ignoresSafeArea()
            
            if isLoading {
                loadingOverlay
            } else if layout.nodes.isEmpty {
                emptyState
            } else {
                graphCanvas
            }
            
            // Toolbar overlay
            VStack {
                HStack {
                    Spacer()
                    graphToolbar
                }
                .padding(TTSpacing.md)
                Spacer()
            }
        }
        .frame(minWidth: 500, minHeight: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: jsonString.hashValue) {
            await buildLayout()
        }
    }
    
    // MARK: - Graph Canvas
    private var graphCanvas: some View {
        GeometryReader { geometry in
            let totalOffset = CGSize(
                width: offset.width + dragOffset.width,
                height: offset.height + dragOffset.height
            )
            let shown = visibleNodes
            let shownIds = Set(shown.map(\.id))
            let viewport = CGRect(origin: .zero, size: geometry.size).insetBy(dx: -200, dy: -200)
            
            ZStack(alignment: .topLeading) {
                // Grid pattern background
                gridPattern(size: geometry.size, offset: totalOffset)
                    .allowsHitTesting(false)
                
                // Edge lines (drawn first, behind nodes)
                Canvas { context, _ in
                    drawEdges(context: context, offset: totalOffset, shownIds: shownIds)
                }
                .allowsHitTesting(false)
                
                // Nodes
                // Only nodes on or near the screen get a view; large documents have thousands.
                ForEach(shown.filter { screenRect(of: $0, offset: totalOffset).intersects(viewport) }) { node in
                    graphNodeView(node)
                        .position(
                            x: (node.position.x + node.size.width / 2) * scale + totalOffset.width,
                            y: (node.position.y + node.size.height / 2) * scale + totalOffset.height
                        )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .onChanged { value in
                        dragOffset = value.translation
                    }
                    .onEnded { value in
                        offset.width += value.translation.width
                        offset.height += value.translation.height
                        dragOffset = .zero
                        saveViewportState()
                    }
            )
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        let base = magnifyBase ?? scale
                        if magnifyBase == nil { magnifyBase = scale }
                        scale = max(minScale, min(maxScale, base * value))
                    }
                    .onEnded { _ in
                        magnifyBase = nil
                        saveViewportState()
                    }
            )
            .onAppear {
                canvasSize = geometry.size
                applyStoredViewportOrFit(size: geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                canvasSize = newSize
            }
        }
    }
    
    // MARK: - Grid Pattern
    private func gridPattern(size: CGSize, offset: CGSize) -> some View {
        Canvas { context, canvasSize in
            let gridSize: CGFloat = 40 * scale
            guard gridSize > 5 else { return }
            
            let opacity = min(1.0, max(0.0, (gridSize - 5) / 20)) * 0.06
            
            let startX = offset.width.truncatingRemainder(dividingBy: gridSize)
            let startY = offset.height.truncatingRemainder(dividingBy: gridSize)
            
            var x = startX
            while x < canvasSize.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: canvasSize.height))
                context.stroke(path, with: .color(Color.ttBorder.opacity(opacity)), lineWidth: 0.5)
                x += gridSize
            }
            
            var y = startY
            while y < canvasSize.height {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: canvasSize.width, y: y))
                context.stroke(path, with: .color(Color.ttBorder.opacity(opacity)), lineWidth: 0.5)
                y += gridSize
            }
        }
    }
    
    // MARK: - Node View
    private func graphNodeView(_ node: GraphNode) -> some View {
        let nodeScale = max(0.5, scale) // Minimum visible scale for readability
        
        return VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: TTSpacing.xs) {
                // Type badge
                Text(node.valueType.badge)
                    .font(TTFont.graph(base: 10, nodeScale: nodeScale, minimum: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.ttTextOnAccent)
                
                Text(node.label)
                    .font(TTFont.graph(base: 11, nodeScale: nodeScale, minimum: 9, weight: .semibold))
                    .foregroundColor(.ttTextOnAccent)
                    .lineLimit(1)
                
                Spacer()
                
                if !node.childIds.isEmpty {
                    HStack(spacing: TTSpacing.xxxs) {
                        Text("\(node.childIds.count)")
                            .font(TTFont.graph(base: 8, nodeScale: nodeScale, minimum: 7, weight: .bold, design: .monospaced))
                            .foregroundColor(.ttTextOnAccent.opacity(0.85))
                        Image(systemName: collapsedNodeIds.contains(node.id) ? "chevron.right" : "chevron.down")
                            .font(TTFont.graph(base: 8, nodeScale: nodeScale, minimum: 7, weight: .bold))
                            .foregroundColor(.ttTextOnAccent.opacity(0.85))
                    }
                }
            }
            .padding(.horizontal, TTSpacing.inputPaddingH)
            .padding(.vertical, TTSpacing.xs)
            .background(
                node.headerColor.opacity(0.85)
                    .overlay(
                        LinearGradient(
                            colors: [.white.opacity(0.05), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            
            // Entries
            if !node.entries.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    let visibleEntries = Array(node.entries.prefix(8))
                    ForEach(Array(visibleEntries.enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: TTSpacing.xxs) {
                            Text(entry.key)
                                .foregroundColor(.ttJsonKey)
                            Text(":")
                                .foregroundColor(.ttJsonBrace.opacity(0.5))
                            Text(entry.value)
                                .foregroundColor(entry.type.badgeColor)
                                .lineLimit(1)
                        }
                        .font(TTFont.graph(base: 10, nodeScale: nodeScale, minimum: 8, design: .monospaced))
                        .padding(.horizontal, TTSpacing.inputPaddingH)
                        .padding(.vertical, TTSpacing.inlineGapSmall)
                    }
                    
                    if node.entries.count > 8 {
                        HStack(spacing: TTSpacing.inlineGapSmall) {
                            Image(systemName: "ellipsis")
                                .font(TTFont.graph(base: 8, nodeScale: nodeScale, minimum: 7))
                            Text("+\(node.entries.count - 8) more")
                                .font(TTFont.graph(base: 9, nodeScale: nodeScale, minimum: 7, design: .monospaced))
                        }
                        .foregroundColor(.ttTextTertiary)
                        .padding(.horizontal, TTSpacing.inputPaddingH)
                        .padding(.vertical, TTSpacing.inlineGapSmall)
                    }
                }
                .padding(.vertical, TTSpacing.xxs)
            }
        }
        .frame(width: max(120, node.size.width * scale))
        .background(
            RoundedRectangle(cornerRadius: max(6, 8 * scale))
                .fill(Color.ttSurface)
                .shadow(
                    color: selectedNodeId == node.id ? node.headerColor.opacity(0.4) : Color.black.opacity(0.2),
                    radius: selectedNodeId == node.id ? 10 : 4,
                    x: 0, y: 2
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: max(6, 8 * scale))
                .stroke(
                    selectedNodeId == node.id ? node.headerColor :
                    (hoveredNodeId == node.id ? Color.ttPrimary.opacity(0.5) : Color.ttBorder.opacity(0.3)),
                    lineWidth: selectedNodeId == node.id ? 2 : 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: max(6, 8 * scale)))
        .onHover { isHovered in
            hoveredNodeId = isHovered ? node.id : nil
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedNodeId = node.id
                if !node.childIds.isEmpty {
                    if collapsedNodeIds.contains(node.id) {
                        collapsedNodeIds.remove(node.id)
                    } else {
                        collapsedNodeIds.insert(node.id)
                    }
                }
                saveGraphState()
            }
        }
    }
    
    // MARK: - Edge Drawing
    private func screenRect(of node: GraphNode, offset: CGSize) -> CGRect {
        CGRect(
            x: node.position.x * scale + offset.width,
            y: node.position.y * scale + offset.height,
            width: node.size.width * scale,
            height: node.size.height * scale
        )
    }

    private func drawEdges(context: GraphicsContext, offset: CGSize, shownIds: Set<String>) {
        let byId = Dictionary(layout.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for edge in layout.edges {
            // An edge is drawn only when both ends are shown (a collapsed node hides its subtree).
            guard shownIds.contains(edge.fromId), shownIds.contains(edge.toId),
                  let fromNode = byId[edge.fromId],
                  let toNode = byId[edge.toId] else { continue }
            
            let fromPoint = CGPoint(
                x: (fromNode.position.x + fromNode.size.width / 2) * scale + offset.width,
                y: (fromNode.position.y + fromNode.size.height) * scale + offset.height
            )
            let toPoint = CGPoint(
                x: (toNode.position.x + toNode.size.width / 2) * scale + offset.width,
                y: toNode.position.y * scale + offset.height
            )
            
            var path = Path()
            path.move(to: fromPoint)
            
            // Bezier curve for smooth edges
            let controlY = (fromPoint.y + toPoint.y) / 2
            path.addCurve(
                to: toPoint,
                control1: CGPoint(x: fromPoint.x, y: controlY),
                control2: CGPoint(x: toPoint.x, y: controlY)
            )
            
            let isHighlighted = selectedNodeId == edge.fromId || selectedNodeId == edge.toId
            context.stroke(
                path,
                with: .color(isHighlighted ? Color.ttPrimary : Color.ttBorder.opacity(0.35)),
                lineWidth: isHighlighted ? 2 : 1
            )
            
            // Arrow at endpoint
            let arrowSize: CGFloat = max(3, 5 * scale)
            var arrowPath = Path()
            arrowPath.move(to: CGPoint(x: toPoint.x - arrowSize, y: toPoint.y - arrowSize * 1.5))
            arrowPath.addLine(to: toPoint)
            arrowPath.addLine(to: CGPoint(x: toPoint.x + arrowSize, y: toPoint.y - arrowSize * 1.5))
            context.fill(
                arrowPath,
                with: .color(isHighlighted ? Color.ttPrimary : Color.ttBorder.opacity(0.35))
            )
        }
    }
    
    // MARK: - Visible Nodes (filtered by collapse state)
    private var visibleNodes: [GraphNode] {
        guard !collapsedNodeIds.isEmpty else { return layout.nodes }
        let byId = Dictionary(layout.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var hidden = Set<String>()
        var stack: [String] = Array(collapsedNodeIds)
        while let id = stack.popLast() {
            guard let node = byId[id] else { continue }
            for childId in node.childIds where hidden.insert(childId).inserted {
                stack.append(childId)
            }
        }
        return layout.nodes.filter { !hidden.contains($0.id) }
    }
    
    // MARK: - Graph Toolbar
    private var graphToolbar: some View {
        HStack(spacing: TTSpacing.tight) {
            // Zoom controls
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    scale = max(minScale, scale * 0.8)
                }
                saveViewportState()
            }) {
                Image(systemName: "minus.magnifyingglass")
                    .font(TTFont.bodyMedium)
            }
            .buttonStyle(.ttGhost)
            .help("Zoom Out")
            
            Text("\(Int(scale * 100))%")
                .font(TTFont.codeSmall)
                .foregroundColor(.ttTextTertiary)
                .frame(width: 44)
                .monospacedDigit()
            
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    scale = min(maxScale, scale * 1.25)
                }
                saveViewportState()
            }) {
                Image(systemName: "plus.magnifyingglass")
                    .font(TTFont.bodyMedium)
            }
            .buttonStyle(.ttGhost)
            .help("Zoom In")
            
            Divider().frame(height: 16)
            
            // Fit to window — uses stored canvasSize
            Button(action: {
                withAnimation(.easeInOut(duration: 0.3)) {
                    fitToWindow(size: canvasSize)
                }
                saveViewportState()
            }) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(TTFont.bodyMedium)
            }
            .buttonStyle(.ttGhost)
            .help("Fit to Window")
            
            // Reset
            Button(action: {
                withAnimation(.easeInOut(duration: 0.3)) {
                    scale = 1.0
                    offset = .zero
                }
                saveViewportState()
            }) {
                Image(systemName: "arrow.counterclockwise")
                    .font(TTFont.bodyMedium)
            }
            .buttonStyle(.ttGhost)
            .help("Reset View")
            
            Divider().frame(height: 16)
            
            // Expand/Collapse all
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if collapsedNodeIds.isEmpty {
                        // Collapse all with children
                        for node in layout.nodes where !node.childIds.isEmpty {
                            collapsedNodeIds.insert(node.id)
                        }
                    } else {
                        collapsedNodeIds.removeAll()
                    }
                    saveGraphState()
                }
            }) {
                Image(systemName: collapsedNodeIds.isEmpty ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                    .font(TTFont.bodyMedium)
            }
            .buttonStyle(.ttGhost)
            .help(collapsedNodeIds.isEmpty ? "Collapse All" : "Expand All")
            
            Divider().frame(height: 16)
            
            // Node count badge
            HStack(spacing: TTSpacing.inlineGapSmall) {
                Circle()
                    .fill(Color.ttPrimary.opacity(0.5))
                    .frame(width: 5, height: 5)
                Text("\(layout.nodes.count)")
                    .font(TTFont.badge)
                    .foregroundColor(.ttTextSecondary)
                Text("nodes")
                    .font(TTFont.badge)
                    .foregroundColor(.ttTextMuted)
            }
        }
        .padding(.horizontal, TTSpacing.md)
        .padding(.vertical, TTSpacing.rowVertical)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.ttSurface.opacity(0.92))
                .shadow(color: .black.opacity(0.2), radius: 6, x: 0, y: 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.ttBorder.opacity(0.15), lineWidth: 0.5)
                )
        )
    }
    
    // MARK: - Loading
    private var loadingOverlay: some View {
        VStack(spacing: TTSpacing.chromeInsetH) {
            ProgressView()
                .scaleEffect(0.8)
                .tint(.ttPrimary)
            Text("Building graph layout...")
                .font(TTFont.codeSmall)
                .foregroundColor(.ttTextTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Empty State
    private var emptyState: some View {
        VStack(spacing: TTSpacing.chromeInsetH) {
            ZStack {
                Circle()
                    .fill(Color.ttSurface.opacity(0.5))
                    .frame(width: 64, height: 64)
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(TTFont.displayMedium)
                    .foregroundColor(.ttTextMuted)
            }
            Text("No Graph Data")
                .font(TTFont.heading3)
                .foregroundColor(.ttTextSecondary)
            Text("Enter valid JSON to visualize its structure")
                .font(TTFont.bodySmall)
                .foregroundColor(.ttTextTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Actions
    
    private func buildLayout() async {
        isLoading = true
        let input = jsonString
        let result = await Task.detached(priority: .userInitiated) {
            JSONGraphLayoutEngine.layout(from: input)
        }.value
        
        layout = result
        isLoading = false
        restoreGraphState()
        if canvasSize != .zero {
            applyStoredViewportOrFit(size: canvasSize)
        }
    }
    
    private func fitToWindow(size: CGSize) {
        guard layout.totalSize.width > 0, layout.totalSize.height > 0 else { return }
        guard size.width > 0, size.height > 0 else { return }
        
        let padding: CGFloat = 80
        let scaleX = (size.width - padding) / layout.totalSize.width
        let scaleY = (size.height - padding) / layout.totalSize.height
        let fitScale = min(scaleX, scaleY, 1.5) // Don't scale up too much
        
        scale = max(minScale, fitScale)
        offset = CGSize(
            width: (size.width - layout.totalSize.width * scale) / 2,
            height: (size.height - layout.totalSize.height * scale) / 2
        )
    }

    private func applyStoredViewportOrFit(size: CGSize) {
        let storedScale = UserDefaults.standard.double(forKey: DefaultsKey.scale)
        if storedScale > 0 {
            scale = max(minScale, min(maxScale, storedScale))
            offset = CGSize(
                width: UserDefaults.standard.double(forKey: DefaultsKey.offsetWidth),
                height: UserDefaults.standard.double(forKey: DefaultsKey.offsetHeight)
            )
        } else {
            fitToWindow(size: size)
        }
    }

    private func restoreGraphState() {
        let validNodeIds = Set(layout.nodes.map(\.id))

        if let rawValue = UserDefaults.standard.string(forKey: DefaultsKey.collapsedNodeIds),
           let data = rawValue.data(using: .utf8),
           let storedIds = try? JSONDecoder().decode([String].self, from: data) {
            collapsedNodeIds = Set(storedIds).intersection(validNodeIds)
        } else {
            collapsedNodeIds.removeAll()
        }

        if let storedSelectedNodeId = UserDefaults.standard.string(forKey: DefaultsKey.selectedNodeId),
           validNodeIds.contains(storedSelectedNodeId) {
            selectedNodeId = storedSelectedNodeId
        } else {
            selectedNodeId = nil
        }
    }

    private func saveViewportState() {
        UserDefaults.standard.set(Double(scale), forKey: DefaultsKey.scale)
        UserDefaults.standard.set(Double(offset.width), forKey: DefaultsKey.offsetWidth)
        UserDefaults.standard.set(Double(offset.height), forKey: DefaultsKey.offsetHeight)
    }

    private func saveGraphState() {
        let sortedIds = Array(collapsedNodeIds).sorted()
        if let data = try? JSONEncoder().encode(sortedIds),
           let json = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(json, forKey: DefaultsKey.collapsedNodeIds)
        }

        if let selectedNodeId {
            UserDefaults.standard.set(selectedNodeId, forKey: DefaultsKey.selectedNodeId)
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.selectedNodeId)
        }
    }
}
