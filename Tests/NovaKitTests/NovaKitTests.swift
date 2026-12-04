// Swift Testing (not XCTest), so `swift test` works with just the Command Line Tools.
import Testing
@testable import NovaKit

@Suite struct PacketTests {
    /// The USB "test" packet embedded in NovaLCT's UsbCmdMaker.MakeTestPackCmd.
    /// It is a write of 3 bytes (01 00 00) to 0x0100000E, serial 0xE5.
    let novaTestPacket: [UInt8] = [0x55, 0xAA, 0x00, 0xE5, 0xFE, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
                                   0x0E, 0x00, 0x00, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x4C, 0x57]

    @Test func encoderReproducesNovaLCTPacket() {
        let r = TGRequest.write(serial: 0xE5, destination: 0, deviceType: .sender,
                                address: 0x0100_000E, data: [0x01, 0x00, 0x00])
        #expect(r.encode() == novaTestPacket)
    }

    @Test func checksum() {
        #expect(TGChecksum.verify(novaTestPacket))
        var bad = novaTestPacket; bad[18] ^= 0xFF
        #expect(!TGChecksum.verify(bad))
    }

    @Test func decodeRequest() {
        let r = TGRequest.decode(novaTestPacket)
        #expect(r?.address == 0x0100_000E)
        #expect(r?.data == [1, 0, 0])
        #expect(r?.opcode == .write)
    }

    @Test func readRequestLayout() {
        let b = TGRequest.read(serial: 7, destination: 2, deviceType: .receivingCard, port: 3, card: 0x0102,
                               address: 0x1400_0000, length: 88).encode()
        #expect(b.count == 20)
        #expect(Array(b[0...1]) == [0x55, 0xAA])
        #expect(b[3] == 7)        // serial
        #expect(b[4] == 0xFE)     // PC
        #expect(b[5] == 2)        // sender
        #expect(b[6] == 1)        // receiving card
        #expect(b[7] == 3)        // port
        #expect(Array(b[8...9]) == [0x02, 0x01])                  // card, little-endian
        #expect(b[10] == 0)       // read
        #expect(Array(b[12...15]) == [0x00, 0x00, 0x00, 0x14])     // low half, then high half
        #expect(Array(b[16...17]) == [88, 0])
        #expect(TGChecksum.verify(b))
    }

    @Test func replyRoundTrip() {
        let r = TGReply(ack: 0, serial: 9, source: 0, destination: 0xFE, deviceType: 0, port: 0, card: 0,
                        opcode: 0, address: 2, data: [0x03, 0x11])
        let b = r.encode()
        #expect(Array(b[0...1]) == [0xAA, 0x55])
        #expect(TGReply.decode(b) == r)
    }

    @Test func streamParserHandlesSplitsJunkAndBadChecksums() {
        let good = TGReply(ack: 0, serial: 1, source: 0, destination: 0xFE, deviceType: 0, port: 0, card: 0,
                           opcode: 0, address: 2, data: [1, 2]).encode()
        var corrupt = good; corrupt[18] ^= 0x55
        var p = TGStreamParser(kind: .replies)
        p.append([0x00, 0x13, 0xAA])          // junk, ending in half a header
        p.append(Array(corrupt))               // bad checksum, must be skipped
        p.append(Array(good[0..<7]))           // split packet
        #expect(p.next() == nil)
        p.append(Array(good[7...]))
        #expect(p.next() == good)
        #expect(p.next() == nil)
    }

    @Test func nameParsingMatchesNovaLCTQuirk() {
        var block = [UInt8](repeating: 0, count: 88)
        block[0] = 0xA8
        block[16] = 0x01   // ignored by NovaLCT's (b16 >> 8) | b17
        block[17] = 5
        for (i, c) in "STAGE".utf8.enumerated() { block[18 + i] = c }
        #expect(NovaClient.parseName(block: block) == "STAGE")
    }

    @Test func discoveryParsing() {
        #expect(LANDiscovery.parse(reply: "rpProMI:VX1000", from: "10.0.0.5")
                == [DiscoveredDevice(ip: "10.0.0.5", port: 5200, info: "VX1000")])
        let sub = LANDiscovery.parse(reply: "rpProMI:H_SUB_CARD@^^@5201_5202", from: "10.0.0.6")
        #expect(sub.map(\.port) == [5201, 5202])
        #expect(LANDiscovery.parse(reply: "rqProMI:", from: "10.0.0.1").isEmpty)
    }
}

@Suite struct ClientTests {
    func makeClient(_ dev: SimulatedDevice) throws -> NovaClient {
        let c = NovaClient(transport: LoopbackTransport(device: dev))
        try c.open()
        return c
    }

    @Test func identifyMCTRL4K() throws {
        let c = try makeClient(.mctrl4k())
        try c.arrangeAddresses()
        let id = try c.identify()
        #expect(id.model.name == "MCTRL4K")
        #expect(id.model.ports == 16)
        #expect(id.name == "SIM MCTRL4K")
        #expect(id.serialNumber == "5A123456789ABCDE")
        #expect(id.maxPacketSize == 512)
    }

    @Test func identifyAllStopsAfterLastSender() throws {
        let c = try makeClient(.vx1000())
        let all = c.identifyAll(maxSenders: 3)
        #expect(all.count == 1)
        #expect(all.first?.model.name == "VX1000")
    }

    @Test func brightnessRoundTrip() throws {
        let dev = SimulatedDevice.vx1000()
        let c = try makeClient(dev)
        let results = c.setBrightness(128, sender: 0, ports: Array(0..<10))
        #expect(results.allSatisfy { $0.error == nil })
        #expect(try c.readBrightness(sender: 0, port: 4) == 128)
        // Every write went to a receiving card with card index 0xFFFF, like NovaLCT.
        let writes = dev.history.filter { $0.opcode == .write && $0.address == TGRegister.globalBrightness }
        #expect(writes.count == 10)
        #expect(writes.allSatisfy { $0.deviceType == .receivingCard && $0.card == 0xFFFF })
    }

    @Test func brightnessOnMissingPortReportsNack() throws {
        let c = try makeClient(.vx1000())
        let r = c.setBrightness(10, sender: 0, ports: [12])
        #expect(r.first?.error == .nack(1))
    }

    @Test func unknownRegisterNacks() throws {
        let c = try makeClient(.mctrl4k())
        #expect(throws: NovaError.nack(1)) { try c.readRegister(0x0500_0000, length: 4) }
    }
}
