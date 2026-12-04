import Foundation

// MARK: - Registers used by screen mapping
//
// All values below were confirmed with REA from NovaLCT 5.9.3 (AddressMapping..cctor,
// Nova.Equipment.Protocol.TGProtocol.dll, sha256 54e60e22…). See the project notes
// (claude/novalct-5.9.3-pass1.md, "Panel mapping") for offsets and evidence IDs.

public enum MappingRegister {
    // Sender (device type 0)

    /// Per-port record, 9 bytes: [master/enable 1][width 2][height 2][offsetX 2][offsetY 2].
    /// Ports 0-3 at 0x02000050, 4-7 at 0x020000B0, 8-15 at 0x02000130, 9 bytes apart.
    public static func portRecord(_ port: Int) -> UInt32 {
        switch port {
        case 0..<4: return 0x0200_0050 + UInt32(9 * port)
        case 4..<8: return 0x0200_00B0 + UInt32(9 * (port - 4))
        default:    return 0x0200_0130 + UInt32(9 * (port - 8))
        }
    }
    public static func portEnable(_ p: Int) -> UInt32 { portRecord(p) }
    public static func portWidth(_ p: Int) -> UInt32 { portRecord(p) + 1 }
    public static func portHeight(_ p: Int) -> UInt32 { portRecord(p) + 3 }
    public static func portOffsetX(_ p: Int) -> UInt32 { portRecord(p) + 5 }
    public static func portOffsetY(_ p: Int) -> UInt32 { portRecord(p) + 7 }

    /// Master/slave flag per port (0 = master). Ports 0-3 at 0x02000018, 4-7 at 0x02000098,
    /// 8-15 at 0x02000100, one byte each.
    public static func masterFlag(_ port: Int) -> UInt32 {
        switch port {
        case 0..<4: return 0x0200_0018 + UInt32(port)
        case 4..<8: return 0x0200_0098 + UInt32(port - 4)
        default:    return 0x0200_0100 + UInt32(port - 8)
        }
    }

    /// Number of receiving cards on a port, 2 bytes (card type Scanner_Card = 0).
    /// Ports 0-7 at 0x03100000 + 32 * port, ports 8+ at 0x03100200 + 32 * (port - 8).
    public static func cardCount(_ port: Int) -> UInt32 {
        port < 8 ? 0x0310_0000 + UInt32(32 * port) : 0x0310_0200 + UInt32(32 * (port - 8))
    }

    /// Position table: 1024 entries of [X lo, X hi, Y lo, Y hi], one per card in cable order.
    public static func positionTable(_ port: Int) -> UInt32 { 0x0300_0000 + UInt32(4096 * port) }
    public static let positionTableEntries = 1024

    /// Input window the sender takes from its video input (DVI index 0).
    public static let dviWidth: UInt32 = 0x0200_0024
    public static let dviHeight: UInt32 = 0x0200_0026
    public static let dviOffsetX: UInt32 = 0x0200_0028
    public static let dviOffsetY: UInt32 = 0x0200_002A
    public static let realDviWidth: UInt32 = 0x0200_002C

    /// "Complex screen" flag, 1 byte (0 = standard rectangular screen, 1 = complex).
    /// NovaLCT writes it for models in CustomTransform.IsSaveScreenCfgToHW (MCTRL4K and VX1000 are).
    public static let complexScreenFlag: UInt32 = 0x0200_004A

    /// Virtual pixel mode, 1 byte (0 = disabled).
    public static let virtualEnable: UInt32 = 0x0310_0100
    /// "3D DVI offset", 8 bytes. NovaLCT writes it for the MCTRL4K family on every send.
    public static let dviOffset3D: UInt32 = 0x0200_0089

    // Receiving card (device type 1)

    /// Card width and height in pixels, 2 bytes each.
    public static let controlWidth: UInt32 = 0x0200_0017
    public static let controlHeight: UInt32 = 0x0200_0019
    /// Zoom flags, 1 byte (0 = no zoom).
    public static let scaleInfo: UInt32 = 0x0200_009A
    /// "Recalculate" command: write 0xAA with reserved byte 8, then wait 3 s.
    public static let recalculate: UInt32 = 0x0100_0012
    public static let recalculateValue: UInt8 = 0xAA
    public static let recalculateID: UInt8 = 8
    public static let recalculateWait: TimeInterval = 3

    public static let maxPorts = 16
}

// MARK: - Layout model

/// One cabinet slot in the grid.
public struct GridCell: Hashable, Codable, Sendable, Comparable {
    public var col: Int
    public var row: Int
    public init(col: Int, row: Int) { self.col = col; self.row = row }
    public static func < (a: GridCell, b: GridCell) -> Bool { (a.row, a.col) < (b.row, b.col) }
}

/// The cabinets wired to one output port, in cable order (first = nearest the processor).
public struct PortChain: Codable, Sendable, Equatable {
    public var port: Int
    public var cells: [GridCell]
    public init(port: Int, cells: [GridCell] = []) { self.port = port; self.cells = cells }
}

/// A wall built from identical cabinets on a grid.
public struct ScreenLayout: Codable, Sendable, Equatable {
    public var name: String
    /// Which cascaded sender (0 = the one the Mac is connected to).
    public var senderIndex: UInt8
    /// Cabinet size in LED pixels.
    public var cabinetWidth: Int
    public var cabinetHeight: Int
    public var columns: Int
    public var rows: Int
    /// Where the wall's top-left pixel sits in the processor's input/output canvas.
    public var originX: Int
    public var originY: Int
    public var chains: [PortChain]

    public init(name: String = "Main wall", senderIndex: UInt8 = 0, cabinetWidth: Int = 128, cabinetHeight: Int = 128,
                columns: Int = 8, rows: Int = 4, originX: Int = 0, originY: Int = 0, chains: [PortChain] = []) {
        self.name = name; self.senderIndex = senderIndex
        self.cabinetWidth = cabinetWidth; self.cabinetHeight = cabinetHeight
        self.columns = columns; self.rows = rows; self.originX = originX; self.originY = originY
        self.chains = chains
    }

    public var widthPixels: Int { columns * cabinetWidth }
    public var heightPixels: Int { rows * cabinetHeight }

    public func chain(_ port: Int) -> [GridCell] { chains.first { $0.port == port }?.cells ?? [] }

    /// Which port a cell is on, and its position in that port's chain.
    public func owner(of cell: GridCell) -> (port: Int, index: Int)? {
        for c in chains { if let i = c.cells.firstIndex(of: cell) { return (c.port, i) } }
        return nil
    }

    public mutating func setChain(_ port: Int, _ cells: [GridCell]) {
        // A cabinet can only be on one port: take these cells off every other port first.
        let taken = Set(cells)
        for i in chains.indices where chains[i].port != port { chains[i].cells.removeAll { taken.contains($0) } }
        if let i = chains.firstIndex(where: { $0.port == port }) { chains[i].cells = cells }
        else { chains.append(PortChain(port: port, cells: cells)) }
        chains.removeAll { $0.cells.isEmpty }
        chains.sort { $0.port < $1.port }
    }

    /// Clicking a cell while drawing a port's chain: append it, or if it is already the last
    /// cell of this port, remove it (undo). A cell on another port moves to this one.
    public mutating func toggle(_ cell: GridCell, port: Int) {
        var c = chain(port)
        if c.last == cell { c.removeLast() }
        else if let i = c.firstIndex(of: cell) { c.removeSubrange(i...) }
        else { c.append(cell) }
        setChain(port, c)
    }

    public mutating func clear(port: Int) { setChain(port, []) }

    /// Drops cells outside the grid (after resizing).
    public mutating func trimToGrid() {
        for i in chains.indices {
            chains[i].cells.removeAll { $0.col < 0 || $0.row < 0 || $0.col >= columns || $0.row >= rows }
        }
        chains.removeAll { $0.cells.isEmpty }
    }
}

// MARK: - Fill patterns

public enum StartCorner: String, Codable, CaseIterable, Sendable {
    case topLeft = "Top left", topRight = "Top right", bottomLeft = "Bottom left", bottomRight = "Bottom right"
}

public struct WiringPattern: Codable, Sendable, Equatable {
    public var start: StartCorner
    /// true: go down/up a column first; false: go along a row first.
    public var vertical: Bool
    /// true: snake (each new line reverses); false: every line starts from the same side.
    public var snake: Bool
    public init(start: StartCorner = .topLeft, vertical: Bool = true, snake: Bool = true) {
        self.start = start; self.vertical = vertical; self.snake = snake
    }

    /// All cells of a rectangle, in the order a cable following this pattern visits them.
    public func order(cols: ClosedRange<Int>, rows: ClosedRange<Int>) -> [GridCell] {
        let colSeq = (start == .topRight || start == .bottomRight) ? Array(cols.reversed()) : Array(cols)
        let rowSeq = (start == .bottomLeft || start == .bottomRight) ? Array(rows.reversed()) : Array(rows)
        var out: [GridCell] = []
        if vertical {
            for (i, c) in colSeq.enumerated() {
                let rs = (snake && i % 2 == 1) ? rowSeq.reversed() : rowSeq
                out += rs.map { GridCell(col: c, row: $0) }
            }
        } else {
            for (i, r) in rowSeq.enumerated() {
                let cs = (snake && i % 2 == 1) ? colSeq.reversed() : colSeq
                out += cs.map { GridCell(col: $0, row: r) }
            }
        }
        return out
    }
}

public extension ScreenLayout {
    /// Wires a rectangle of cells to one port with a pattern.
    mutating func fill(port: Int, cols: ClosedRange<Int>, rows: ClosedRange<Int>, pattern: WiringPattern) {
        setChain(port, pattern.order(cols: cols, rows: rows))
    }

    /// Walks the whole wall with a pattern and hands out `perPort` cabinets to ports
    /// firstPort, firstPort+1, ... Returns how many cabinets were left unassigned.
    @discardableResult
    mutating func autoDistribute(perPort: Int, pattern: WiringPattern, firstPort: Int = 0, portCount: Int) -> Int {
        guard perPort > 0, columns > 0, rows > 0 else { return 0 }
        chains = []
        let all = pattern.order(cols: 0...(columns - 1), rows: 0...(rows - 1))
        var port = firstPort, i = 0
        while i < all.count && port < portCount {
            setChain(port, Array(all[i..<min(i + perPort, all.count)]))
            i += perPort; port += 1
        }
        return max(0, all.count - i)
    }
}

// MARK: - Validation

public struct MappingIssue: Sendable, Equatable, CustomStringConvertible {
    public enum Level: Sendable { case error, warning }
    public let level: Level
    public let message: String
    public var description: String { (level == .error ? "Error: " : "Warning: ") + message }
}

public extension ScreenLayout {
    /// Gigabit port budget commonly quoted for Novastar senders (8-bit, 60 Hz).
    /// Exceeding it is not blocked, only flagged.
    static let pixelsPerPortGuideline = 655_360

    func validate(portCount: Int?) -> [MappingIssue] {
        var out: [MappingIssue] = []
        if cabinetWidth <= 0 || cabinetHeight <= 0 { out.append(.init(level: .error, message: "Cabinet size must be more than 0 pixels.")) }
        if columns <= 0 || rows <= 0 { out.append(.init(level: .error, message: "The wall needs at least one column and one row.")) }
        if originX < 0 || originY < 0 { out.append(.init(level: .error, message: "Wall position can't be negative.")) }
        if originX + widthPixels > 65_535 || originY + heightPixels > 65_535 {
            out.append(.init(level: .error, message: "Wall is too large: positions must stay under 65,536 pixels."))
        }
        if chains.allSatisfy({ $0.cells.isEmpty }) { out.append(.init(level: .error, message: "No cabinets are wired to any port yet.")) }
        let maxPorts = min(portCount ?? MappingRegister.maxPorts, MappingRegister.maxPorts)
        var seen = Set<GridCell>()
        for c in chains where !c.cells.isEmpty {
            if c.port < 0 || c.port >= maxPorts {
                out.append(.init(level: .error, message: "Port \(c.port + 1) doesn't exist on this processor (it has \(maxPorts))."))
            }
            if c.cells.count > MappingRegister.positionTableEntries {
                out.append(.init(level: .error, message: "Port \(c.port + 1) has \(c.cells.count) cabinets; the limit is 1024."))
            }
            for cell in c.cells {
                if cell.col < 0 || cell.row < 0 || cell.col >= columns || cell.row >= rows {
                    out.append(.init(level: .error, message: "Port \(c.port + 1) has a cabinet outside the grid."))
                }
                if !seen.insert(cell).inserted {
                    out.append(.init(level: .error, message: "Column \(cell.col + 1), row \(cell.row + 1) is on two ports."))
                }
            }
            let px = c.cells.count * cabinetWidth * cabinetHeight
            if px > Self.pixelsPerPortGuideline {
                out.append(.init(level: .warning, message: "Port \(c.port + 1) carries \(px.formatted()) pixels, over the usual \(Self.pixelsPerPortGuideline.formatted()) per gigabit port."))
            }
        }
        return out
    }
}

// MARK: - Plan (what gets written)

public struct Rect16: Equatable, Sendable, Codable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
}

/// Computed hardware values for one port, matching NovaLCT's
/// HardwareDistributionCaculator.GetSenderAndPortRectRegion.
public struct PortPlan: Equatable, Sendable {
    public var port: Int
    /// Port bounding box, X/Y relative to the input window.
    public var region: Rect16
    /// Each card's position inside the port box, in cable order.
    public var positions: [(x: Int, y: Int)]
    public var cardSizes: [(w: Int, h: Int)]
    public static func == (a: PortPlan, b: PortPlan) -> Bool {
        a.port == b.port && a.region == b.region
            && a.positions.map { [$0.x, $0.y] } == b.positions.map { [$0.x, $0.y] }
            && a.cardSizes.map { [$0.w, $0.h] } == b.cardSizes.map { [$0.w, $0.h] }
    }
}

public struct MappingPlan: Equatable, Sendable {
    public var sender: UInt8
    /// Input window: bounding box of every cabinet on this sender, in input coordinates.
    public var inputWindow: Rect16
    public var ports: [PortPlan]

    public init(layout: ScreenLayout) {
        sender = layout.senderIndex
        struct Cab { var port: Int; var x: Int; var y: Int; var w: Int; var h: Int }
        var cabsByPort: [(Int, [Cab])] = []
        for c in layout.chains.sorted(by: { $0.port < $1.port }) where !c.cells.isEmpty {
            cabsByPort.append((c.port, c.cells.map {
                Cab(port: c.port, x: layout.originX + $0.col * layout.cabinetWidth,
                    y: layout.originY + $0.row * layout.cabinetHeight, w: layout.cabinetWidth, h: layout.cabinetHeight)
            }))
        }
        let all = cabsByPort.flatMap { $0.1 }
        let minX = all.map(\.x).min() ?? 0, minY = all.map(\.y).min() ?? 0
        let maxX = all.map { $0.x + $0.w }.max() ?? 0, maxY = all.map { $0.y + $0.h }.max() ?? 0
        inputWindow = Rect16(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        ports = cabsByPort.map { port, cabs in
            let px = cabs.map(\.x).min()!, py = cabs.map(\.y).min()!
            let pmx = cabs.map { $0.x + $0.w }.max()!, pmy = cabs.map { $0.y + $0.h }.max()!
            return PortPlan(port: port,
                            region: Rect16(x: px - minX, y: py - minY, width: pmx - px, height: pmy - py),
                            positions: cabs.map { ($0.x - px, $0.y - py) },
                            cardSizes: cabs.map { ($0.w, $0.h) })
        }
    }

    /// The 4096-byte position table for a port: entries repeat the chain to fill all 1024
    /// slots, exactly like NovaLCT (index % count).
    public static func positionTable(_ p: PortPlan) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(MappingRegister.positionTableEntries * 4)
        for i in 0..<MappingRegister.positionTableEntries {
            let pos = p.positions[i % p.positions.count]
            out += [UInt8(pos.x & 0xFF), UInt8(pos.x >> 8 & 0xFF), UInt8(pos.y & 0xFF), UInt8(pos.y >> 8 & 0xFF)]
        }
        return out
    }
}

/// One step of a send. Writes are split into packets of the sender's max size by the client.
public struct MappingStep: Sendable {
    public enum Kind: Sendable {
        case write(destination: UInt8, deviceType: TGDeviceType, port: UInt8, card: UInt16,
                   address: UInt32, data: [UInt8], reserved: UInt8, timeout: TimeInterval)
        case pause(TimeInterval)
    }
    public let label: String
    public let kind: Kind
}

func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }

public extension MappingPlan {
    /// The write sequence NovaLCT's ScreenCofigAccessor.SendScreenInfoToHW makes for a sender
    /// that has no model-specific accessor (MCTRL4K, VX1000), for one standard screen with
    /// no redundancy, no zoom, no virtual pixels and no free routing.
    ///
    /// Deviation: NovaLCT addresses the master-port and virtual-mode writes to every sender
    /// (0xFF). This sends them to the layout's sender only.
    func steps(model: NovaModel, portCount: Int, settleTime: TimeInterval = MappingRegister.recalculateWait) -> [MappingStep] {
        var s: [MappingStep] = []
        let d = sender
        func w(_ label: String, _ addr: UInt32, _ data: [UInt8], dt: TGDeviceType = .sender,
               port: UInt8 = 0, card: UInt16 = 0, reserved: UInt8 = 0, timeout: TimeInterval = 1, dest: UInt8? = nil) {
            s.append(MappingStep(label: label, kind: .write(destination: dest ?? d, deviceType: dt, port: port, card: card,
                                                            address: addr, data: data, reserved: reserved, timeout: timeout)))
        }
        // 1. Every output port is a master port (SendScreenParametersProcessor.SendMasterPortFlag).
        for p in 0..<min(portCount, MappingRegister.maxPorts) { w("Port \(p + 1): master", MappingRegister.masterFlag(p), [0]) }
        // 2. Standard (not complex) screen.
        w("Standard screen flag", MappingRegister.complexScreenFlag, [0])
        // 3. Virtual pixel mode off.
        w("Virtual pixel mode off", MappingRegister.virtualEnable, [0])
        // 4. MCTRL4K only (NSCardType.MCTRL4K = 4355 in Set3DDVIOffset's model list):
        //    "3D DVI offset" d1 = input window X + width, d2-d4 unused here.
        if model.id == 0x1103 {
            let edge = inputWindow.x + inputWindow.width
            w("Input offset (MCTRL4K)", MappingRegister.dviOffset3D, le16(edge) + [0, 0, 0, 0, 0, 0],
              port: TGAddress.broadcastPort, card: TGAddress.broadcastCard)
        }
        // 5. Input window. Width is rounded up to a multiple of 8; the real width goes separately.
        let roundedW = inputWindow.width % 8 == 0 ? inputWindow.width : (inputWindow.width / 8 + 1) * 8
        w("Input window X", MappingRegister.dviOffsetX, le16(inputWindow.x))
        w("Input window Y", MappingRegister.dviOffsetY, le16(inputWindow.y))
        w("Input window width", MappingRegister.dviWidth, le16(roundedW))
        w("Input window height", MappingRegister.dviHeight, le16(inputWindow.height))
        w("Input window real width", MappingRegister.realDviWidth, le16(inputWindow.width))
        // 6. Port regions, card counts, master/enable byte.
        for p in ports {
            let n = "Port \(p.port + 1)"
            w("\(n): X", MappingRegister.portOffsetX(p.port), le16(p.region.x))
            w("\(n): Y", MappingRegister.portOffsetY(p.port), le16(p.region.y))
            w("\(n): width", MappingRegister.portWidth(p.port), le16(p.region.width))
            w("\(n): height", MappingRegister.portHeight(p.port), le16(p.region.height))
            w("\(n): \(p.positions.count) cards", MappingRegister.cardCount(p.port), le16(p.positions.count))
            w("\(n): enable as master", MappingRegister.portEnable(p.port), [0])
        }
        // 7. Position tables.
        for p in ports {
            w("Port \(p.port + 1): card positions", MappingRegister.positionTable(p.port), Self.positionTable(p), timeout: 3)
        }
        // 8. No zoom on the receiving cards.
        for p in ports {
            w("Port \(p.port + 1): no zoom", MappingRegister.scaleInfo, [0], dt: .receivingCard,
              port: UInt8(p.port), card: TGAddress.broadcastCard)
        }
        // 9. Each card's size.
        for p in ports {
            for (i, sz) in p.cardSizes.enumerated() {
                w("Port \(p.port + 1) card \(i + 1): width", MappingRegister.controlWidth, le16(sz.w),
                  dt: .receivingCard, port: UInt8(p.port), card: UInt16(i))
                w("Port \(p.port + 1) card \(i + 1): height", MappingRegister.controlHeight, le16(sz.h),
                  dt: .receivingCard, port: UInt8(p.port), card: UInt16(i))
            }
        }
        // 10. Recalculate on every card, then give them time.
        w("Recalculate", MappingRegister.recalculate, [MappingRegister.recalculateValue], dt: .receivingCard,
          port: TGAddress.broadcastPort, card: TGAddress.broadcastCard, reserved: MappingRegister.recalculateID,
          timeout: 5, dest: TGAddress.broadcastSender)
        s.append(MappingStep(label: "Wait for cards to apply", kind: .pause(settleTime)))
        return s
    }
}

// MARK: - Reading the current mapping

public struct PixelPoint: Sendable, Equatable, Codable {
    public var x: Int, y: Int
    public init(x: Int, y: Int) { self.x = x; self.y = y }
}

public struct PortReadback: Sendable, Equatable {
    public var port: Int
    public var masterByte: UInt8
    public var region: Rect16
    public var cardCount: Int
    /// Positions of the first `cardCount` cards, inside the port box, in cable order.
    public var positions: [PixelPoint]
}

public struct MappingReadback: Sendable, Equatable {
    public var sender: UInt8
    public var inputWindow: Rect16
    public var realWidth: Int
    public var ports: [PortReadback]
    /// Size reported by the first card of the first wired port, when it answered (best effort).
    public var cardWidth: Int?
    public var cardHeight: Int?

    /// Turns a readback into a grid layout when every card position lines up with the given
    /// cabinet size. Returns nil when it doesn't (mixed sizes or odd offsets).
    public func toLayout(cabinetWidth: Int, cabinetHeight: Int, name: String = "Read from processor") -> ScreenLayout? {
        guard cabinetWidth > 0, cabinetHeight > 0 else { return nil }
        var chains: [PortChain] = []
        var maxCol = 0, maxRow = 0
        for p in ports where p.cardCount > 0 {
            var cells: [GridCell] = []
            for pos in p.positions {
                let x = p.region.x + pos.x, y = p.region.y + pos.y
                guard x % cabinetWidth == 0, y % cabinetHeight == 0 else { return nil }
                let cell = GridCell(col: x / cabinetWidth, row: y / cabinetHeight)
                maxCol = max(maxCol, cell.col); maxRow = max(maxRow, cell.row)
                cells.append(cell)
            }
            chains.append(PortChain(port: p.port, cells: cells))
        }
        guard !chains.isEmpty else { return nil }
        return ScreenLayout(name: name, senderIndex: sender, cabinetWidth: cabinetWidth, cabinetHeight: cabinetHeight,
                            columns: maxCol + 1, rows: maxRow + 1, originX: inputWindow.x, originY: inputWindow.y,
                            chains: chains)
    }
}
