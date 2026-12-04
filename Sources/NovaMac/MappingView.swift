import SwiftUI
import AppKit
import NovaKit

/// One color per output, so chains are easy to tell apart.
enum PortColors {
    static let all: [Color] = [
        .red, .orange, .yellow, .green, .mint, .teal, .cyan, .blue,
        .indigo, .purple, .pink, .brown,
        Color(red: 0.62, green: 0.80, blue: 0.20), Color(red: 0.90, green: 0.45, blue: 0.70),
        Color(red: 0.35, green: 0.55, blue: 0.95), .gray,
    ]
    static func of(_ port: Int) -> Color { all[((port % all.count) + all.count) % all.count] }
}

struct MappingView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        // HStack, not HSplitView: the split view sizes itself to the inspector's full scroll
        // content height, which pushed the whole window layout off screen.
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                MappingToolbar()
                Divider()
                MappingCanvas()
                    .frame(minWidth: 360, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                Divider()
                // No fixedSize here: when SwiftUI works out the window's minimum size it offers a
                // near-zero width, and a fixed-height wrapped Text then grows to hundreds of lines.
                Text("Editing \(model.selected.name). Click cabinets in cable order to add them to Output \(model.activePort + 1), or drag across them. Click the last one again to take it off. Option-click removes any cabinet. Click another wall to switch to that processor.")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3)
                    .layoutPriority(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            MappingInspector()
                .frame(width: 340)
                .frame(maxHeight: .infinity)
        }
        .alert("Send to \(model.selected.name)?", isPresented: $model.showSendConfirm) {
            Button("Send") { model.sendMapping(save: false) }
            Button("Send and save") { model.sendMapping(save: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.sendSummary)
        }
        .alert("Send the whole show?", isPresented: $model.showSendAllConfirm) {
            Button("Send all") { model.sendAll(save: false) }
            Button("Send all and save") { model.sendAll(save: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.sendAllSummary)
        }
        .alert("Save to \(model.selected.name)?", isPresented: $model.showSaveConfirm) {
            Button("Save") { model.saveToProcessor() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.saveSummary)
        }
    }
}

// MARK: - Toolbar

struct MappingToolbar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Picker("Processor", selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                ForEach(model.show.processors) { p in Text(p.name).tag(p.id) }
            }
            .labelsHidden()
            .frame(maxWidth: 180)
            Button { model.importLayout() } label: { Image(systemName: "square.and.arrow.down").accessibilityLabel("Import layout") }
                .help("Import a layout file into this processor")
            Button { model.exportLayout() } label: { Image(systemName: "square.and.arrow.up").accessibilityLabel("Export layout") }
                .help("Export this processor's layout")
            Divider().frame(height: 18)
            Button { model.undoLayout() } label: { Image(systemName: "arrow.uturn.backward").accessibilityLabel("Undo") }
                .keyboardShortcut("z", modifiers: [.command])
                .disabled(model.layoutUndo.isEmpty)
                .help("Undo (⌘Z)")
            Spacer(minLength: 8)
            Toggle("All walls", isOn: $model.showAllWalls).toggleStyle(.checkbox).fixedSize()
                .help("Show every processor's wall, placed by its stage position")
            Toggle("Cable order", isOn: $model.showCableOrder).toggleStyle(.checkbox).fixedSize()
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

// MARK: - Canvas

/// Where each processor's wall sits on screen. Walls are placed by their stage position (pixels).
struct StageGeometry {
    struct Wall {
        let id: UUID
        let x: Int, y: Int
        let layout: ScreenLayout
    }
    let walls: [Wall]
    let scale: CGFloat
    let offset: CGPoint
    let minX: Int, minY: Int

    init(size: CGSize, walls: [Wall], padding: CGFloat = 20, labelSpace: CGFloat = 20) {
        self.walls = walls
        let minX = walls.map(\.x).min() ?? 0
        let minY = walls.map(\.y).min() ?? 0
        let maxX = walls.map { $0.x + max($0.layout.widthPixels, 1) }.max() ?? 1
        let maxY = walls.map { $0.y + max($0.layout.heightPixels, 1) }.max() ?? 1
        let bw = CGFloat(max(maxX - minX, 1)), bh = CGFloat(max(maxY - minY, 1))
        let w = max(1, size.width - 2 * padding), h = max(1, size.height - 2 * padding - labelSpace)
        scale = min(w / bw, h / bh)
        offset = CGPoint(x: (size.width - bw * scale) / 2, y: (size.height - bh * scale + labelSpace) / 2)
        self.minX = minX; self.minY = minY
    }

    func wall(_ id: UUID) -> Wall? { walls.first { $0.id == id } }

    func rect(_ w: Wall, _ c: GridCell) -> CGRect {
        let l = w.layout
        return CGRect(x: offset.x + CGFloat(w.x - minX + c.col * l.cabinetWidth) * scale,
                      y: offset.y + CGFloat(w.y - minY + c.row * l.cabinetHeight) * scale,
                      width: CGFloat(l.cabinetWidth) * scale, height: CGFloat(l.cabinetHeight) * scale)
    }

    func bounds(_ w: Wall) -> CGRect {
        CGRect(x: offset.x + CGFloat(w.x - minX) * scale, y: offset.y + CGFloat(w.y - minY) * scale,
               width: CGFloat(w.layout.widthPixels) * scale, height: CGFloat(w.layout.heightPixels) * scale)
    }

    func center(_ w: Wall, _ c: GridCell) -> CGPoint { let r = rect(w, c); return CGPoint(x: r.midX, y: r.midY) }

    func cell(_ w: Wall, at p: CGPoint) -> GridCell? {
        let l = w.layout
        let cw = CGFloat(l.cabinetWidth) * scale, ch = CGFloat(l.cabinetHeight) * scale
        guard cw > 0, ch > 0 else { return nil }
        let o = bounds(w).origin
        let c = Int(floor((p.x - o.x) / cw)), r = Int(floor((p.y - o.y) / ch))
        guard c >= 0, r >= 0, c < l.columns, r < l.rows else { return nil }
        return GridCell(col: c, row: r)
    }

    /// The wall under a point, preferring `preferred` when walls overlap.
    func wall(at p: CGPoint, preferred: UUID) -> Wall? {
        if let w = wall(preferred), bounds(w).contains(p) { return w }
        return walls.last { bounds($0).contains(p) }
    }
}

/// Drag bookkeeping. A plain object held by @StateObject, since @State needs a macro
/// plugin the Command Line Tools don't ship.
final class DragTracker: ObservableObject {
    var dragging = false
    var removing = false
    var ignoring = false
    var lastCell: GridCell?
    var lastPoint: CGPoint?
}

/// Draws one wall: cells colored by output, labels, cable runs.
struct WallPainter {
    let geo: StageGeometry
    let wall: StageGeometry.Wall
    let active: Bool
    let activePort: Int?
    let showCableOrder: Bool
    var highlight: (port: Int, index: Int)? = nil
    var title: String? = nil
    /// Health page: cells painted over in a color, crossed out, or with a second line of text.
    var marks: [GridCell: Color] = [:]
    var crossed: Set<GridCell> = []
    var notes: [GridCell: String] = [:]

    func draw(_ ctx: GraphicsContext) {
        let l = wall.layout
        let dim = active ? 1.0 : 0.45
        let cellMin = min(CGFloat(l.cabinetWidth), CGFloat(l.cabinetHeight)) * geo.scale
        let fontSize = max(8, min(14, cellMin / 4))
        var owner: [GridCell: (port: Int, index: Int)] = [:]
        for c in l.chains { for (i, cell) in c.cells.enumerated() { owner[cell] = (c.port, i) } }

        if let title {
            let b = geo.bounds(wall)
            ctx.draw(Text(title).font(.system(size: 12, weight: active ? .semibold : .regular)).foregroundColor(active ? .primary : .secondary),
                     at: CGPoint(x: b.minX, y: b.minY - 10), anchor: .leading)
        }

        for r in 0..<l.rows {
            for c in 0..<l.columns {
                let cell = GridCell(col: c, row: r)
                let rect = geo.rect(wall, cell).insetBy(dx: 1.5, dy: 1.5)
                let shape = Path(roundedRect: rect, cornerRadius: min(6, rect.width / 8))
                if let o = owner[cell] {
                    let color = PortColors.of(o.port)
                    let strong = o.port == activePort
                    ctx.fill(shape, with: .color(color.opacity((strong ? 0.55 : 0.32) * dim)))
                    ctx.stroke(shape, with: .color(color.opacity(dim)), lineWidth: strong ? 2 : 1)
                    if rect.width > 22 && rect.height > 18 {
                        let label = Text("\(o.port + 1).\(o.index + 1)")
                            .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
                            .foregroundColor(active ? .primary : .secondary)
                        ctx.draw(label, at: CGPoint(x: rect.midX, y: rect.minY + fontSize * 0.9 + 2))
                    }
                } else {
                    ctx.fill(shape, with: .color(Color.secondary.opacity(0.08 * dim)))
                    ctx.stroke(shape, with: .color(Color.secondary.opacity(0.35 * dim)), lineWidth: 1)
                }
                if let m = marks[cell] {
                    ctx.fill(shape, with: .color(m.opacity(0.7)))
                    ctx.stroke(shape, with: .color(m), lineWidth: 3)
                }
                if crossed.contains(cell) {
                    var x = Path()
                    let r = rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22)
                    x.move(to: CGPoint(x: r.minX, y: r.minY)); x.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
                    x.move(to: CGPoint(x: r.maxX, y: r.minY)); x.addLine(to: CGPoint(x: r.minX, y: r.maxY))
                    ctx.stroke(x, with: .color(.white), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                if let n = notes[cell], rect.width > 30, rect.height > 34 {
                    ctx.draw(Text(n).font(.system(size: max(8, fontSize - 1), design: .monospaced)).foregroundColor(.primary),
                             at: CGPoint(x: rect.midX, y: rect.maxY - fontSize * 0.9 - 2))
                }
                if let h = highlight, let o = owner[cell], o.port == h.port, o.index == h.index {
                    ctx.fill(shape, with: .color(.white.opacity(0.9)))
                    ctx.stroke(shape, with: .color(.black), lineWidth: 3)
                }
            }
        }

        guard showCableOrder else { return }
        for chain in l.chains where !chain.cells.isEmpty {
            let color = PortColors.of(chain.port).opacity(dim)
            let pts = chain.cells.map { geo.center(wall, $0) }
            var path = Path()
            path.addLines(pts)
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: chain.port == activePort ? 3 : 2,
                                                                    lineCap: .round, lineJoin: .round))
            for i in pts.indices.dropFirst() {
                let a = pts[i - 1], b = pts[i]
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                let ang = atan2(b.y - a.y, b.x - a.x)
                let s = max(5, min(10, cellMin / 7))
                var arrow = Path()
                arrow.move(to: CGPoint(x: mid.x + cos(ang) * s, y: mid.y + sin(ang) * s))
                arrow.addLine(to: CGPoint(x: mid.x + cos(ang + 2.5) * s, y: mid.y + sin(ang + 2.5) * s))
                arrow.addLine(to: CGPoint(x: mid.x + cos(ang - 2.5) * s, y: mid.y + sin(ang - 2.5) * s))
                arrow.closeSubpath()
                ctx.fill(arrow, with: .color(color))
            }
            // Where the cable from the processor plugs in.
            let start = pts[0]
            let d = max(10, min(18, cellMin / 4))
            let dot = Path(ellipseIn: CGRect(x: start.x - d / 2, y: start.y - d / 2, width: d, height: d))
            ctx.fill(dot, with: .color(color))
            ctx.stroke(dot, with: .color(.white.opacity(dim)), lineWidth: 1.5)
        }
    }
}

struct MappingCanvas: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var drag = DragTracker()

    private func walls() -> [StageGeometry.Wall] {
        if model.showAllWalls {
            return model.show.processors.map { StageGeometry.Wall(id: $0.id, x: $0.stageX, y: $0.stageY, layout: $0.layout) }
        }
        return [StageGeometry.Wall(id: model.selectedID, x: 0, y: 0, layout: model.layout)]
    }

    var body: some View {
        GeometryReader { proxy in
            let ws = walls()
            let geo = StageGeometry(size: proxy.size, walls: ws)
            Canvas { ctx, _ in
                for w in ws where w.id != model.selectedID { painter(geo, w).draw(ctx) }
                if let w = geo.wall(model.selectedID) { painter(geo, w).draw(ctx) }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in dragTo(v.location, geo) }
                    .onEnded { _ in drag.dragging = false; drag.ignoring = false; drag.lastCell = nil; drag.lastPoint = nil }
            )
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func painter(_ geo: StageGeometry, _ w: StageGeometry.Wall) -> WallPainter {
        let active = w.id == model.selectedID
        let name = model.processor(w.id)?.name ?? ""
        return WallPainter(geo: geo, wall: w, active: active, activePort: active ? model.activePort : nil,
                           showCableOrder: model.showCableOrder,
                           title: model.showAllWalls && model.show.processors.count > 1 ? name : nil)
    }

    // MARK: Clicking and dragging

    private func dragTo(_ p: CGPoint, _ geo: StageGeometry) {
        if !drag.dragging {
            drag.dragging = true
            // A click on another processor's wall switches to it instead of editing.
            guard let w = geo.wall(at: p, preferred: model.selectedID) else { drag.ignoring = true; return }
            if w.id != model.selectedID { model.select(w.id); drag.ignoring = true; return }
            guard let cell = geo.cell(w, at: p) else { drag.ignoring = true; return }
            drag.removing = NSEvent.modifierFlags.contains(.option)
            model.pushUndo()
            if drag.removing { model.removeCell(cell) } else { model.layout.toggle(cell, port: model.activePort) }
            drag.lastCell = cell; drag.lastPoint = p
            return
        }
        guard !drag.ignoring, let w = geo.wall(model.selectedID) else { return }
        // Walk from the last point to this one so fast drags don't skip cabinets.
        let from = drag.lastPoint ?? p
        let dist = hypot(p.x - from.x, p.y - from.y)
        let cellMin = min(CGFloat(w.layout.cabinetWidth), CGFloat(w.layout.cabinetHeight)) * geo.scale
        let step = max(2, cellMin / 4)
        let n = max(1, Int(dist / step))
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            let q = CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t)
            if let cell = geo.cell(w, at: q), cell != drag.lastCell { enter(cell) }
        }
        drag.lastPoint = p
    }

    private func enter(_ cell: GridCell) {
        drag.lastCell = cell
        if drag.removing { model.removeCell(cell); return }
        var c = model.layout.chain(model.activePort)
        if c.count >= 2, c[c.count - 2] == cell { c.removeLast() }   // dragging back undoes
        else if !c.contains(cell) { c.append(cell) }
        else { return }
        model.layout.setChain(model.activePort, c)
    }
}

// MARK: - Inspector

struct MappingInspector: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                wall
                outputs
                autoWire
                check
                processor
                wholeShow
            }
            .padding(14)
        }
    }

    // Wall size and position

    private var columns: Binding<Int> {
        Binding(get: { model.layout.columns }, set: { model.resize(columns: $0, rows: model.layout.rows) })
    }
    private var rows: Binding<Int> {
        Binding(get: { model.layout.rows }, set: { model.resize(columns: model.layout.columns, rows: $0) })
    }

    private var stageX: Binding<Int> {
        Binding(get: { model.selected.stageX }, set: { model.show.processors[model.selectedIndex].stageX = $0 })
    }
    private var stageY: Binding<Int> {
        Binding(get: { model.selected.stageY }, set: { model.show.processors[model.selectedIndex].stageY = $0 })
    }

    private var wall: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Name").foregroundStyle(.secondary)
                    TextField("Name", text: $model.layout.name).gridCellColumns(3)
                }
                GridRow {
                    Text("Cabinet").foregroundStyle(.secondary)
                    TextField("W", value: $model.layout.cabinetWidth, format: .number).frame(width: 64)
                    Text("x")
                    TextField("H", value: $model.layout.cabinetHeight, format: .number).frame(width: 64)
                }
                GridRow {
                    Text("Grid").foregroundStyle(.secondary)
                    Stepper(value: columns, in: 1...128) { Text("\(model.layout.columns) cols") }
                    Text("")
                    Stepper(value: rows, in: 1...128) { Text("\(model.layout.rows) rows") }
                }
                GridRow {
                    Text("Position").foregroundStyle(.secondary)
                    TextField("X", value: $model.layout.originX, format: .number).frame(width: 64)
                    Text(",")
                    TextField("Y", value: $model.layout.originY, format: .number).frame(width: 64)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("Wall is \(model.layout.widthPixels) x \(model.layout.heightPixels) px. Position is where its top-left pixel sits in the processor's input.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            Divider().padding(.vertical, 2)
            HStack {
                Text("On stage").foregroundStyle(.secondary)
                TextField("X", value: stageX, format: .number).frame(width: 64)
                Text(",")
                TextField("Y", value: stageY, format: .number).frame(width: 64)
            }
            Text("Only for the picture: where this wall sits next to the others, in pixels. The processor never sees it.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("\(model.selected.name) wall", systemImage: "square.grid.3x3")
        }
    }

    // Outputs

    private var outputs: some View {
        GroupBox {
            VStack(spacing: 2) {
                ForEach(0..<model.mappingPortCount, id: \.self) { p in portRow(p) }
            }
            HStack {
                Text("\(model.layout.chains.reduce(0) { $0 + $1.cells.count }) of \(model.layout.columns * model.layout.rows) cabinets wired")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear all") { model.clearAllPorts() }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(model.layout.chains.isEmpty)
            }
            .padding(.top, 4)
        } label: {
            Label("Outputs on \(model.mappingModel.name)", systemImage: "cable.connector")
        }
    }

    private func portRow(_ p: Int) -> some View {
        let count = model.layout.chain(p).count
        let load = Double(model.portPixels(p)) / Double(ScreenLayout.pixelsPerPortGuideline)
        let active = p == model.activePort
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(PortColors.of(p)).frame(width: 12, height: 12)
            Text("Output \(p + 1)").fontWeight(active ? .semibold : .regular).frame(width: 74, alignment: .leading)
            Text(count == 0 ? "–" : "\(count)").monospacedDigit().frame(width: 30, alignment: .trailing)
            ProgressView(value: min(load, 1))
                .tint(load > 1 ? .red : (load > 0.9 ? .orange : PortColors.of(p)))
                .frame(maxWidth: .infinity)
                .help("\(model.portPixels(p).formatted()) px of about \(ScreenLayout.pixelsPerPortGuideline.formatted()) per output")
            Button { model.clearPort(p) } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless)
                .opacity(count == 0 ? 0 : 1)
                .disabled(count == 0)
                .help("Clear Output \(p + 1)")
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(active ? Color.accentColor.opacity(0.15) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { model.activePort = p }
    }

    // Auto wiring

    private var autoWire: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Start at", selection: $model.mappingPattern.start) {
                    ForEach(StartCorner.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Run", selection: $model.mappingPattern.vertical) {
                    Text("Down/up columns").tag(true)
                    Text("Along rows").tag(false)
                }
                Toggle("Snake (each line turns back)", isOn: $model.mappingPattern.snake).toggleStyle(.checkbox)
                Stepper(value: $model.perPort, in: 1...1024) { Text("\(model.perPort) cabinets per output") }
                Button { model.autoWire() } label: {
                    Label("Wire whole wall from Output \(model.activePort + 1)", systemImage: "wand.and.stars")
                }
                Divider()
                Text("Or fill an area for Output \(model.activePort + 1) only:").font(.callout)
                Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow {
                        Text("Columns").foregroundStyle(.secondary)
                        Stepper("\(model.fillFromCol)", value: $model.fillFromCol, in: 1...max(model.layout.columns, 1))
                        Text("to")
                        Stepper("\(model.fillToCol)", value: $model.fillToCol, in: 1...max(model.layout.columns, 1))
                    }
                    GridRow {
                        Text("Rows").foregroundStyle(.secondary)
                        Stepper("\(model.fillFromRow)", value: $model.fillFromRow, in: 1...max(model.layout.rows, 1))
                        Text("to")
                        Stepper("\(model.fillToRow)", value: $model.fillToRow, in: 1...max(model.layout.rows, 1))
                    }
                }
                Button { fillArea() } label: { Label("Fill area", systemImage: "rectangle.dashed") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Wire automatically", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
        }
    }

    private func fillArea() {
        let fc = model.fillFromCol, tc = model.fillToCol, fr = model.fillFromRow, tr = model.fillToRow
        let c0 = min(fc, tc) - 1, c1 = min(max(fc, tc), model.layout.columns) - 1
        let r0 = min(fr, tr) - 1, r1 = min(max(fr, tr), model.layout.rows) - 1
        guard c0 <= c1, r0 <= r1 else { return }
        model.fillActivePort(cols: c0...c1, rows: r0...r1)
    }

    // Problems

    private var check: some View {
        let issues = model.mappingIssues
        return GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if issues.isEmpty {
                    Label("Ready to send", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                ForEach(Array(issues.enumerated()), id: \.offset) { _, i in
                    Label(i.message, systemImage: i.level == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(i.level == .error ? .red : .orange)
                        .font(.callout)
                }
                let w = model.mappingPlan.inputWindow
                if w.width > 0 {
                    Text("Input window \(w.width) x \(w.height) at (\(w.x), \(w.y))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Check", systemImage: "checklist")
        }
    }

    // Read, send and save one processor

    private var processor: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if model.isConnected {
                    HStack {
                        Button { model.readMappingFromProcessor() } label: {
                            Label("Read", systemImage: "arrow.down.circle")
                        }
                        .disabled(model.isBusy)
                        Button { model.showSaveConfirm = true } label: {
                            Label("Save…", systemImage: "externaldrive.badge.checkmark")
                        }
                        .disabled(model.isBusy)
                        .help("Keep what's running now after a power cycle")
                        Spacer()
                        Button { model.requestSendMapping() } label: {
                            Label("Send…", systemImage: "arrow.up.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy)
                    }
                    if !model.mappingStepLabel.isEmpty {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(model.mappingStepLabel).font(.caption).lineLimit(1)
                            Spacer()
                            Button("Stop") { model.cancelMapping() }
                        }
                    }
                    Text("Send is live only unless you pick Send and save. Save keeps whatever is running now.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Connect \(model.selected.name) to read, send or save. You can design and save shows offline.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(model.selected.name, systemImage: "cpu")
        }
    }

    // Every processor at once

    private var wholeShow: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.show.processors) { p in
                    let s = model.state(p.id)
                    HStack(alignment: .top, spacing: 6) {
                        Circle().fill(!s.problems.isEmpty ? Color.orange : (s.connected ? Color.green : Color.gray))
                            .frame(width: 8, height: 8).padding(.top, 4)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name).font(.callout)
                            Text(s.problems.first ?? s.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                HStack {
                    Button("Read all") { model.readAll() }.disabled(!model.anyConnected)
                    Spacer()
                    Button("Send all…") { model.requestSendAll() }.disabled(!model.anyConnected)
                }
                if !model.mappingStatus.isEmpty {
                    Text(model.mappingStatus).font(.callout).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Whole show", systemImage: "rectangle.3.group")
        }
    }
}
