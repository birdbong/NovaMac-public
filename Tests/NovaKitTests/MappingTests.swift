import Foundation
import Testing
@testable import NovaKit

@Suite struct MappingRegisterTests {
    /// Addresses from NovaLCT's AddressMapping (REA-confirmed, see project notes).
    @Test func portRecordAddresses() {
        #expect(MappingRegister.portRecord(0) == 0x0200_0050)
        #expect(MappingRegister.portRecord(3) == 0x0200_0050 + 27)
        #expect(MappingRegister.portRecord(4) == 0x0200_00B0)
        #expect(MappingRegister.portRecord(7) == 0x0200_00B0 + 27)
        #expect(MappingRegister.portRecord(8) == 0x0200_0130)
        #expect(MappingRegister.portRecord(15) == 0x0200_0130 + 63)
        #expect(MappingRegister.portWidth(0) == 0x0200_0051)
        #expect(MappingRegister.portHeight(0) == 0x0200_0053)
        #expect(MappingRegister.portOffsetX(0) == 0x0200_0055)
        #expect(MappingRegister.portOffsetY(0) == 0x0200_0057)
    }

    @Test func otherPerPortAddresses() {
        #expect(MappingRegister.masterFlag(0) == 0x0200_0018)
        #expect(MappingRegister.masterFlag(5) == 0x0200_0099)
        #expect(MappingRegister.masterFlag(9) == 0x0200_0101)
        #expect(MappingRegister.cardCount(1) == 0x0310_0020)
        #expect(MappingRegister.cardCount(8) == 0x0310_0200)
        #expect(MappingRegister.cardCount(9) == 0x0310_0220)
        #expect(MappingRegister.positionTable(2) == 0x0300_2000)
    }
}

@Suite struct LayoutTests {
    @Test func verticalSnakeFromTopLeft() {
        let o = WiringPattern(start: .topLeft, vertical: true, snake: true).order(cols: 0...1, rows: 0...1)
        #expect(o == [GridCell(col: 0, row: 0), GridCell(col: 0, row: 1), GridCell(col: 1, row: 1), GridCell(col: 1, row: 0)])
    }

    @Test func horizontalRasterFromBottomRight() {
        let o = WiringPattern(start: .bottomRight, vertical: false, snake: false).order(cols: 0...1, rows: 0...1)
        #expect(o == [GridCell(col: 1, row: 1), GridCell(col: 0, row: 1), GridCell(col: 1, row: 0), GridCell(col: 0, row: 0)])
    }

    @Test func cellMovesBetweenPorts() {
        var l = ScreenLayout(columns: 2, rows: 1)
        l.toggle(GridCell(col: 0, row: 0), port: 0)
        l.toggle(GridCell(col: 0, row: 0), port: 1)
        #expect(l.chain(0).isEmpty)
        #expect(l.chain(1) == [GridCell(col: 0, row: 0)])
        // Clicking the last cell again removes it.
        l.toggle(GridCell(col: 0, row: 0), port: 1)
        #expect(l.chains.isEmpty)
    }

    @Test func autoDistribute() {
        var l = ScreenLayout(columns: 4, rows: 3)
        let left = l.autoDistribute(perPort: 5, pattern: WiringPattern(), portCount: 2)
        #expect(l.chain(0).count == 5)
        #expect(l.chain(1).count == 5)
        #expect(left == 2)
    }

    @Test func validationFindsProblems() {
        var l = ScreenLayout(cabinetWidth: 256, cabinetHeight: 256, columns: 4, rows: 4)
        l.chains = [PortChain(port: 0, cells: [GridCell(col: 0, row: 0)]),
                    PortChain(port: 12, cells: [GridCell(col: 0, row: 0)])]
        let issues = l.validate(portCount: 10)
        #expect(issues.contains { $0.level == .error && $0.message.contains("Port 13") })
        #expect(issues.contains { $0.level == .error && $0.message.contains("two ports") })

        var big = ScreenLayout(cabinetWidth: 256, cabinetHeight: 256, columns: 4, rows: 4)
        big.fill(port: 0, cols: 0...3, rows: 0...3, pattern: WiringPattern())   // 16 x 65,536 px
        #expect(big.validate(portCount: 16).contains { $0.level == .warning })
        #expect(!big.validate(portCount: 16).contains { $0.level == .error })
    }
}

@Suite struct PlanTests {
    /// 4 x 2 wall of 128 px cabinets at (100, 50). Port 1 takes the left half, port 2 the right.
    func sampleLayout() -> ScreenLayout {
        var l = ScreenLayout(cabinetWidth: 128, cabinetHeight: 128, columns: 4, rows: 2, originX: 100, originY: 50)
        l.fill(port: 0, cols: 0...1, rows: 0...1, pattern: WiringPattern(start: .topLeft, vertical: true, snake: true))
        l.fill(port: 1, cols: 2...3, rows: 0...1, pattern: WiringPattern(start: .topLeft, vertical: true, snake: true))
        return l
    }

    @Test func regionsMatchNovaLCTRules() {
        let plan = MappingPlan(layout: sampleLayout())
        #expect(plan.inputWindow == Rect16(x: 100, y: 50, width: 512, height: 256))
        #expect(plan.ports.count == 2)
        // Port box X/Y are relative to the input window (GetSenderAndPortRectRegion: num5 - num).
        #expect(plan.ports[0].region == Rect16(x: 0, y: 0, width: 256, height: 256))
        #expect(plan.ports[1].region == Rect16(x: 256, y: 0, width: 256, height: 256))
        // Card positions are relative to the port box (XInPort = X - num5), in cable order.
        let p1 = plan.ports[1].positions.map { [$0.x, $0.y] }
        #expect(p1 == [[0, 0], [0, 128], [128, 128], [128, 0]])
    }

    @Test func positionTableRepeatsChain() {
        let plan = MappingPlan(layout: sampleLayout())
        let t = MappingPlan.positionTable(plan.ports[1])
        #expect(t.count == 4096)
        #expect(Array(t[0..<16]) == [0, 0, 0, 0, 0, 0, 128, 0, 128, 0, 128, 0, 128, 0, 0, 0])
        #expect(Array(t[16..<20]) == [0, 0, 0, 0])   // entry 4 = entry 0
    }

    @Test func stepsForMCTRL4K() {
        let plan = MappingPlan(layout: sampleLayout())
        let steps = plan.steps(model: NovaModel(id: 0x1103), portCount: 16, settleTime: 0)
        let writes = steps.compactMap { s -> (UInt32, [UInt8], UInt8, UInt8)? in
            if case let .write(dest, _, _, _, a, d, r, _) = s.kind { return (a, d, r, dest) }
            return nil
        }
        // 3D DVI offset: right edge of the input window = 100 + 512 = 612.
        let dvi3d = writes.first { $0.0 == MappingRegister.dviOffset3D }
        #expect(dvi3d?.1 == [0x64, 0x02, 0, 0, 0, 0, 0, 0])
        // Input width 512 is already a multiple of 8.
        #expect(writes.first { $0.0 == MappingRegister.dviWidth }?.1 == [0x00, 0x02])
        #expect(writes.first { $0.0 == MappingRegister.cardCount(1) }?.1 == [4, 0])
        // Recalculate goes to every sender with reserved byte 8.
        let recalc = writes.last!
        #expect(recalc.0 == MappingRegister.recalculate)
        #expect(recalc.1 == [0xAA])
        #expect(recalc.2 == 8)
        #expect(recalc.3 == 0xFF)
        // VX1000 does not get the 3D DVI offset write.
        let vx = plan.steps(model: NovaModel(id: 0x620C), portCount: 10, settleTime: 0)
        #expect(!vx.contains { if case let .write(_, _, _, _, a, _, _, _) = $0.kind { return a == MappingRegister.dviOffset3D }; return false })
    }

    @Test func inputWidthRoundsUpToEight() {
        var l = ScreenLayout(cabinetWidth: 100, cabinetHeight: 100, columns: 1, rows: 1)
        l.fill(port: 0, cols: 0...0, rows: 0...0, pattern: WiringPattern())
        let steps = MappingPlan(layout: l).steps(model: NovaModel(id: 0x620C), portCount: 10, settleTime: 0)
        func data(_ a: UInt32) -> [UInt8]? {
            for s in steps { if case let .write(_, _, _, _, addr, d, _, _) = s.kind, addr == a { return d } }
            return nil
        }
        #expect(data(MappingRegister.dviWidth) == [104, 0])
        #expect(data(MappingRegister.realDviWidth) == [100, 0])
    }

    @Test func reservedByteIsOnTheWire() {
        var r = TGRequest.write(serial: 1, destination: 0xFF, deviceType: .receivingCard, port: 0xFF, card: 0xFFFF,
                                address: MappingRegister.recalculate, data: [0xAA])
        r.reserved = 8
        let b = r.encode()
        #expect(b[11] == 8)
        #expect(TGRequest.decode(b)?.reserved == 8)
    }
}

@Suite struct MappingRoundTripTests {
    @Test func sendThenReadBack() throws {
        let dev = SimulatedDevice.vx1000()
        dev.maxPacketSize = 512
        let client = NovaClient(transport: LoopbackTransport(device: dev))
        try client.open()
        var l = ScreenLayout(cabinetWidth: 128, cabinetHeight: 128, columns: 6, rows: 3, originX: 0, originY: 0)
        l.fill(port: 0, cols: 0...2, rows: 0...2, pattern: WiringPattern(start: .bottomLeft, vertical: false, snake: true))
        l.fill(port: 3, cols: 3...5, rows: 0...2, pattern: WiringPattern(start: .topRight, vertical: true, snake: false))
        let plan = MappingPlan(layout: l)
        try client.sendMapping(plan.steps(model: dev.model, portCount: 10, settleTime: 0), partSize: 512)

        #expect(dev.recalculateCount == 1)
        #expect(dev.memory(MappingRegister.cardCount(3), 2) == [9, 0])
        // A 4096-byte table goes out as 8 parts of 512 bytes at increasing addresses.
        let tableWrites = dev.history.filter {
            $0.opcode == .write && (MappingRegister.positionTable(0)..<MappingRegister.positionTable(0) + 4096).contains($0.address)
        }
        #expect(tableWrites.count == 8)
        #expect(tableWrites.map(\.address) == (0..<8).map { MappingRegister.positionTable(0) + UInt32($0 * 512) })
        #expect(dev.cardWrites[.init(port: 3, card: 8, address: MappingRegister.controlWidth)] == [128, 0])

        let back = try client.readMapping(sender: 0, portCount: 10, partSize: 512)
        #expect(back.inputWindow == Rect16(x: 0, y: 0, width: 768, height: 384))
        #expect(back.cardWidth == 128)
        #expect(back.cardHeight == 128)
        let rebuilt = back.toLayout(cabinetWidth: 128, cabinetHeight: 128)
        #expect(rebuilt?.chains == l.chains)
        #expect(rebuilt?.columns == 6)
        #expect(rebuilt?.rows == 3)
    }

    @Test func layoutSurvivesJSON() throws {
        var l = ScreenLayout(name: "Stage left", columns: 3, rows: 2)
        l.fill(port: 2, cols: 0...2, rows: 0...1, pattern: WiringPattern())
        let data = try JSONEncoder().encode(l)
        #expect(try JSONDecoder().decode(ScreenLayout.self, from: data) == l)
    }
}
