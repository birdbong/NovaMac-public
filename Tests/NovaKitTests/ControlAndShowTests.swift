import Foundation
import Testing
@testable import NovaKit

private func client(_ dev: SimulatedDevice) throws -> NovaClient {
    let c = NovaClient(transport: LoopbackTransport(device: dev))
    try c.open()
    return c
}

@Suite struct ControlTests {
    /// REA-confirmed addresses (AddressMapping..cctor byte reads).
    @Test func addresses() {
        #expect(ControlRegister.saveSender == 0x0100_0001)
        #expect(ControlRegister.storeCardsToFlash == 0x0100_0011)
        #expect(ControlRegister.blackout == 0x0200_0100)
        #expect(ControlRegister.testPattern == 0x0200_0101)
        #expect(ControlRegister.freeze == 0x0200_0102)
        #expect(TestPattern.red.rawValue == 2 && TestPattern.white.rawValue == 5 && TestPattern.aging.rawValue == 10)
    }

    @Test func normalUsesNovaLCTSequence() throws {
        let dev = SimulatedDevice.mctrl4k()
        let c = try client(dev)
        try c.setNormal(sender: 0, port: 2)
        let w = dev.history.filter { $0.opcode == .write }
        #expect(w.map(\.address) == [ControlRegister.freeze, ControlRegister.testPattern, ControlRegister.testPattern, ControlRegister.blackout])
        #expect(w.map { $0.data[0] } == [0, 1, 0, 0])
        #expect(w.allSatisfy { $0.deviceType == .receivingCard && $0.port == 2 && $0.card == 0xFFFF })
    }

    @Test func patternThenClearsBlackAndFreeze() throws {
        let dev = SimulatedDevice.mctrl4k()
        let c = try client(dev)
        try c.setBlackout(true, sender: 0, port: 0)
        #expect(dev.control(ControlRegister.blackout, port: 0) == 255)
        try c.setTestPattern(.white, sender: 0, port: 0, card: 3)
        #expect(dev.control(ControlRegister.testPattern, port: 0, card: 3) == 5)
        #expect(dev.control(ControlRegister.blackout, port: 0, card: 3) == 0)
    }

    @Test func saveWritesWhatNovaLCTWrites() throws {
        let dev = SimulatedDevice.vx1000()
        dev.cardStoreBusy = 0.05
        let c = try client(dev)
        let r = try c.saveToFlash(sender: 0, cabinetPixels: 1, checkPort: 0, ports: [0, 1], senderSettle: 0)
        #expect(r.senderSaved && r.cardsStored && r.cardsConfirmed)
        #expect(dev.senderSaveCount == 1 && dev.cardStoreCount == 1)
        let save = dev.history.first { $0.address == ControlRegister.saveSender && $0.opcode == .write }
        #expect(save?.reserved == 6 && save?.deviceType == .sender && save?.data == [0])
        let store = dev.history.first { $0.address == ControlRegister.storeCardsToFlash }
        #expect(store?.reserved == 6 && store?.deviceType == .receivingCard && store?.port == 0xFF && store?.card == 0xFFFF)
        let status = dev.history.last { $0.address == ControlRegister.cardParameterBlock && $0.opcode == .read }
        #expect(status?.reserved == 9 && status?.readLength == 256)
    }

    @Test func onlySavedSettingsSurvivePowerCycle() throws {
        let dev = SimulatedDevice.mctrl4k()
        dev.cardStoreBusy = 0
        let c = try client(dev)
        var l = ScreenLayout(cabinetWidth: 128, cabinetHeight: 128, columns: 2, rows: 2)
        l.fill(port: 0, cols: 0...1, rows: 0...1, pattern: WiringPattern())
        let steps = MappingPlan(layout: l).steps(model: dev.model, portCount: 16, settleTime: 0)
        try c.sendMapping(steps, partSize: 512)
        _ = c.setBrightness(100, sender: 0, ports: [0])
        dev.powerCycle()
        #expect(dev.memory(MappingRegister.cardCount(0), 2) == [0, 0])     // never saved
        #expect(try c.readBrightness(sender: 0, port: 0) == 255)

        try c.sendMapping(steps, partSize: 512)
        _ = c.setBrightness(100, sender: 0, ports: [0])
        _ = try c.saveToFlash(sender: 0, cabinetPixels: 1, checkPort: 0, ports: [0], senderSettle: 0)
        try c.setTestPattern(.red, sender: 0, port: 0)
        dev.powerCycle()
        #expect(dev.memory(MappingRegister.cardCount(0), 2) == [4, 0])
        #expect(try c.readBrightness(sender: 0, port: 0) == 100)
        #expect(dev.control(ControlRegister.testPattern, port: 0) == nil)  // patterns don't survive
    }
}

@Suite struct ShowFileTests {
    @Test func roundTripAndLegacyLayout() throws {
        var s = ShowFile.starter()
        s.processors[0].layout.fill(port: 1, cols: 0...3, rows: 0...1, pattern: WiringPattern())
        s.processors[1].brightness = 180
        let back = try ShowFile.decode(s.encoded())
        #expect(back == s)

        var l = ScreenLayout(name: "Old wall", senderIndex: 1, columns: 3, rows: 1)
        l.fill(port: 0, cols: 0...2, rows: 0...0, pattern: WiringPattern())
        let legacy = try ShowFile.decode(JSONEncoder().encode(l))
        #expect(legacy.processors.count == 1)
        #expect(legacy.processors[0].layout == l)
        #expect(legacy.processors[0].senderIndex == 1)
    }

    @Test func connectionStrings() {
        #expect(ConnectionSpec.parse("host:10.0.0.5:5300") == ConnectionSpec(kind: .network, host: "10.0.0.5", tcpPort: 5300))
        #expect(ConnectionSpec.parse("serial:/dev/cu.SLAB_USBtoUART")?.serialPath == "/dev/cu.SLAB_USBtoUART")
        #expect(ConnectionSpec.parse("demo:vx1000")?.demoModelID == 0x620C)
        let a = UUID(), b = UUID()
        let net = ConnectionSpec(kind: .network, host: "10.0.0.5")
        #expect(net.key(for: a) == net.key(for: b))                       // cascaded senders share a link
        let demo = ConnectionSpec(kind: .demo)
        #expect(demo.key(for: a) != demo.key(for: b))                     // demos never do
    }

    @Test func identityCheck() {
        var p = RigProcessor(name: "Left", modelID: 0x1103, expectedSerial: "AA")
        let id = DeviceIdentity(senderIndex: 0, model: NovaModel(id: 0x620C), serialNumber: "BB", name: "", maxPacketSize: 256)
        #expect(p.check(id).problems.count == 2)
        p.modelID = 0x620C; p.expectedSerial = ""
        #expect(p.check(id).ok)
    }

    @Test func sendAndReadOneProcessor() throws {
        let dev = SimulatedDevice.vx1000()
        dev.cardStoreBusy = 0
        let c = try client(dev)
        let id = try c.identify()
        var p = RigProcessor(name: "Right", modelID: 0x620C, brightness: 77)
        p.layout = ScreenLayout(cabinetWidth: 192, cabinetHeight: 108, columns: 4, rows: 2)
        _ = p.layout.autoDistribute(perPort: 2, pattern: WiringPattern(), portCount: 10)
        let r = try c.sendShowProcessor(p, identity: id, save: true, settleTime: 0, senderSettle: 0)
        #expect(r.mappingSent && r.brightnessPorts == 4 && r.save?.senderSaved == true)
        let back = try c.readShowProcessor(p, identity: id)
        #expect(back.layout?.chains == p.layout.chains)
        #expect(back.brightness == 77)
    }
}
