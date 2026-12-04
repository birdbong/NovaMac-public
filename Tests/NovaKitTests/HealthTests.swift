import Foundation
import Testing
@testable import NovaKit

@Suite struct HealthTests {
    /// REA-confirmed addresses and offsets.
    @Test func registers() {
        #expect(HealthRegister.senderStatus == 0x0200_0000 && HealthRegister.senderStatusLength == 512)
        #expect(HealthRegister.linkByteOffsets == [31, 159, 294, 295])
        #expect(HealthRegister.inputSignal == 0x0200_0017 && HealthRegister.inputFrameTime == 0x0200_001C)
        #expect(HealthRegister.cardMonitor == 0x0A00_0000 && HealthRegister.cardMonitorLength == 82)
    }

    @Test func decoding() {
        var block = [UInt8](repeating: 0, count: 512)
        block[31] = 0b0101; block[159] = 0b1000; block[294] = 0xF1
        let links = HealthRegister.links(from: block, portCount: 10)
        #expect(links == [true, false, true, false, false, false, false, true, true, false])
        let v = HealthRegister.decodeCard([0x81, 20, 0xAD, 0xB1])   // valid+negative, 10 °C, 45 %, 4.9 V
        #expect(v.temperature == -10 && v.humidity == 45 && v.voltage == 4.9)
        #expect(HealthRegister.decodeCard([0x00, 20, 0x00, 0x00]).temperature == nil)
    }

    func mappedDevice() throws -> (SimulatedDevice, NovaClient, ScreenLayout) {
        let dev = SimulatedDevice.vx1000()
        let c = NovaClient(transport: LoopbackTransport(device: dev))
        try c.open()
        var l = ScreenLayout(cabinetWidth: 128, cabinetHeight: 128, columns: 4, rows: 3)
        _ = l.autoDistribute(perPort: 6, pattern: WiringPattern(), portCount: 10)
        try c.sendMapping(MappingPlan(layout: l).steps(model: dev.model, portCount: 10, settleTime: 0), partSize: 512)
        return (dev, c, l)
    }

    @Test func readsHealthyWall() throws {
        let (_, c, _) = try mappedDevice()
        let expected = try c.readCardCounts(sender: 0, portCount: 10)
        #expect(expected == [0: 6, 1: 6])
        let h = try c.readHealth(sender: 0, expected: expected, portCount: 10, partSize: 512)
        #expect(h.answeringCards == 12 && h.expectedCards == 12)
        #expect(h.inputSignal == true)
        #expect(h.refreshHz == 60)
        #expect(h.ports.allSatisfy { $0.link == true })
        #expect(h.ports[0].maxTemperature == 33)
    }

    @Test func cableBreakAlarmsAfterTwoChecksAndClears() throws {
        let (dev, c, l) = try mappedDevice()
        let expected = [0: 6, 1: 6]
        let tracker = HealthTracker()
        let id = UUID()
        func check() -> [HealthEvent] {
            tracker.ingest(id: id, name: "VX", layout: l,
                           result: Result { try c.readHealth(sender: 0, expected: expected, portCount: 10, partSize: 512, cardTimeout: 0.05) })
        }
        #expect(check().isEmpty)
        var f = SimulatedDevice.Faults(); f.breakPort = 0; f.breakAfter = 3
        dev.setFaults(f)
        #expect(check().isEmpty)                       // one miss isn't an alarm yet
        let e = check()
        #expect(e.count == 1 && e[0].severity == .alarm)
        #expect(e[0].message.contains("cabinets 4–6 of 6") && e[0].message.contains("after cabinet 3"))
        #expect(tracker.missingCards[id]?[0] == [3, 4, 5])
        dev.setFaults(SimulatedDevice.Faults())
        let back = check()
        #expect(back.count == 1 && back[0].severity == .ok)
        #expect(tracker.problems[id]?.isEmpty == true)
    }

    @Test func linkDownHotCardAndSignal() throws {
        let (dev, c, l) = try mappedDevice()
        let expected = [0: 6, 1: 6]
        var th = HealthThresholds(); th.missesBeforeAlarm = 1
        let tracker = HealthTracker(thresholds: th)
        let id = UUID()
        var f = SimulatedDevice.Faults(); f.linkDownPort = 1; f.hotPort = 0; f.hotIndex = 2; f.noSignal = true
        dev.setFaults(f)
        let h = try c.readHealth(sender: 0, expected: expected, portCount: 10, partSize: 512, cardTimeout: 0.05)
        #expect(h.ports[1].link == false && h.ports[1].answering == 0)
        let e = tracker.ingest(id: id, name: "VX", layout: l, result: .success(h))
        let kinds = Set(tracker.problems[id]!.map(\.kind))
        #expect(kinds == [.noSignal, .linkDown(port: 1), .hot(port: 0, index: 2)])
        #expect(e.count == 3)
        // The dead link's cabinets aren't reported a second time.
        #expect(!kinds.contains(.cabinetsMissing(port: 1)))
    }

    /// Ack 1 means the card didn't reply; ack 4 means it replied but doesn't know the block.
    @Test func ackCodes() throws {
        let (dev, c, _) = try mappedDevice()
        var f = SimulatedDevice.Faults(); f.noMonitorBlock = true
        dev.setFaults(f)
        let h = try c.readHealth(sender: 0, expected: [0: 6, 1: 6], portCount: 10, partSize: 512)
        #expect(h.answeringCards == 12 && h.ports[0].maxTemperature == nil)
        f.noMonitorBlock = false; f.breakPort = 1; f.breakAfter = 4
        dev.setFaults(f)
        let h2 = try c.readHealth(sender: 0, expected: [0: 6, 1: 6], portCount: 10, partSize: 512)
        #expect(h2.ports[1].answering == 4 && h2.ports[1].link == true)
    }

    @Test func unreachableProcessor() {
        let tracker = HealthTracker()
        let id = UUID()
        _ = tracker.ingest(id: id, name: "Left", layout: nil, result: .failure(NovaError.timeout))
        let e = tracker.ingest(id: id, name: "Left", layout: nil, result: .failure(NovaError.timeout))
        #expect(e.first?.message.contains("isn't answering") == true)
        // A different error on the next check doesn't raise it again.
        #expect(tracker.ingest(id: id, name: "Left", layout: nil, result: .failure(NovaError.notConnected)).isEmpty)
    }

    @Test func temperatureDriftIsNotANewEvent() {
        var th = HealthThresholds(); th.missesBeforeAlarm = 1
        let tracker = HealthTracker(thresholds: th)
        let id = UUID()
        func snap(_ t: Double) -> ProcessorHealth {
            ProcessorHealth(time: Date(), inputSignal: true, refreshHz: 60,
                            ports: [PortHealth(port: 0, link: true, expected: 1,
                                               cards: [CardHealth(index: 0, answered: true, temperature: t, voltage: 5, humidity: nil)])])
        }
        #expect(tracker.ingest(id: id, name: "L", layout: nil, result: .success(snap(85))).count == 1)
        #expect(tracker.ingest(id: id, name: "L", layout: nil, result: .success(snap(86))).isEmpty)
        // Stays hot until it drops 2 °C under the limit, so it doesn't flap at 69.9/70.1.
        #expect(tracker.ingest(id: id, name: "L", layout: nil, result: .success(snap(69))).isEmpty)
        #expect(tracker.ingest(id: id, name: "L", layout: nil, result: .success(snap(67.5))).first?.severity == .ok)
    }
}
