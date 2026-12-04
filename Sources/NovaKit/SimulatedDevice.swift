import Foundation

/// A fake sender that answers TG requests from memory. Used by `novasim` and the tests.
/// Behaviour is modelled on what NovaLCT expects. Real hardware may differ in details,
/// such as how it answers broadcast writes; those are guesses.
public final class SimulatedDevice {
    public let model: NovaModel
    public var name: String
    public var serialNumber: [UInt8]
    public var maxPacketSize: UInt16
    public var ports: Int
    /// Brightness per output port (all cards on a port share it here).
    public private(set) var brightness: [UInt8: UInt8] = [:]
    /// Any other register written, for inspection.
    public private(set) var otherWrites: [UInt32: [UInt8]] = [:]
    /// Sender register memory, byte by byte (mapping registers, position tables).
    public private(set) var senderMemory: [UInt32: UInt8] = [:]
    /// Receiving-card writes by (port, card, address). Broadcast port/card are kept as 0xFF/0xFFFF.
    public private(set) var cardWrites: [CardKey: [UInt8]] = [:]
    /// How many recalculate commands (0x01000012 <- 0xAA, reserved 8) arrived.
    public private(set) var recalculateCount = 0
    /// Saves: sender settings (0x01000001) and receiving-card stores (0x01000011).
    public private(set) var senderSaveCount = 0
    public private(set) var cardStoreCount = 0
    /// What survives a power cycle.
    private var flashSenderMemory: [UInt32: UInt8] = [:]
    private var flashCardWrites: [CardKey: [UInt8]] = [:]
    private var flashBrightness: [UInt8: UInt8] = [:]
    /// Faults for testing the health monitor.
    public struct Faults: Sendable, Equatable {
        /// Cable break on this output after `breakAfter` cabinets (0 = the first cable, so no link).
        public var breakPort: Int?
        public var breakAfter = 0
        /// This output has no link at all.
        public var linkDownPort: Int?
        /// One card runs hot (port, index).
        public var hotPort: Int?
        public var hotIndex = 0
        public var noSignal = false
        /// Cards answer the monitoring block with ack 4 (unknown command), like old firmware might.
        public var noMonitorBlock = false
        public init() {}
        public var summary: String {
            var s: [String] = []
            if let p = breakPort { s.append("output \(p + 1) cable break after cabinet \(breakAfter)") }
            if let p = linkDownPort { s.append("output \(p + 1) link down") }
            if let p = hotPort { s.append("output \(p + 1) cabinet \(hotIndex + 1) at 85 °C") }
            if noSignal { s.append("no input signal") }
            return s.isEmpty ? "no faults" : s.joined(separator: ", ")
        }
    }
    public var faults = Faults()

    public func setFaults(_ f: Faults) {
        lock.lock(); faults = f; lock.unlock()
    }

    /// Cards don't answer for a moment after a store, like real cards writing flash (Guess).
    public var cardStoreBusy: TimeInterval = 0.3
    private var cardsBusyUntil = Date.distantPast
    public struct CardKey: Hashable, Sendable { public let port: UInt8; public let card: UInt16; public let address: UInt32 }
    /// Every request seen, newest last.
    public private(set) var history: [TGRequest] = []
    private let lock = NSLock()

    public init(modelID: UInt16, name: String, serialNumber: [UInt8] = [0x5A, 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE],
                maxPacketSize: UInt16 = 512, ports: Int? = nil) {
        self.model = NovaModel(id: modelID)
        self.name = name
        self.serialNumber = serialNumber
        self.maxPacketSize = maxPacketSize
        self.ports = ports ?? model.ports ?? 4
        for p in 0..<self.ports { brightness[UInt8(p)] = 255 }
        flashBrightness = brightness
    }

    /// Like switching the processor off and on: only what was saved comes back.
    /// Test patterns, black and freeze are cleared.
    public func powerCycle() {
        lock.lock(); defer { lock.unlock() }
        senderMemory = flashSenderMemory
        brightness = flashBrightness
        cardWrites = flashCardWrites.filter { !Self.controlRegisters.contains($0.key.address) }
        cardsBusyUntil = .distantPast
    }

    static let controlRegisters: Set<UInt32> = [ControlRegister.blackout, ControlRegister.testPattern, ControlRegister.freeze]

    /// Current value of a card control register (blackout, test pattern, freeze) for a port,
    /// looking at the per-card value first, then the whole-port (0xFFFF) one. nil = never written.
    public func control(_ address: UInt32, port: UInt8, card: UInt16 = TGAddress.broadcastCard) -> UInt8? {
        lock.lock(); defer { lock.unlock() }
        if card != TGAddress.broadcastCard, let v = cardWrites[CardKey(port: port, card: card, address: address)]?.first { return v }
        return cardWrites[CardKey(port: port, card: TGAddress.broadcastCard, address: address)]?.first
    }

    public static func mctrl4k() -> SimulatedDevice { SimulatedDevice(modelID: 0x1103, name: "SIM MCTRL4K") }
    public static func vx1000() -> SimulatedDevice {
        SimulatedDevice(modelID: 0x620C, name: "SIM VX1000", serialNumber: [0x6B, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    }

    /// What the UDP discovery reply says after "rpProMI:".
    public var discoveryInfo: String { "\(model.name)@\(name)" }

    /// Handles one request. Returns nil when no reply should be sent.
    public func handle(_ req: TGRequest) -> TGReply? {
        lock.lock(); defer { lock.unlock() }
        history.append(req)
        // This sim is sender index 0. It answers requests sent to sender 0xFF too: NovaLCT waits
        // for an ack on most of its 0xFF writes (screen mapping, recalculate), so real senders
        // must answer them (Likely). The one it never waits on is the sort-order write.
        let isBroadcast = req.destination == TGAddress.broadcastSender
        guard req.destination == 0 || isBroadcast else { return nil }
        let silent = isBroadcast && req.opcode == .write && req.address == TGRegister.sortOrder

        func reply(_ ack: UInt8 = 0, _ data: [UInt8] = []) -> TGReply {
            TGReply(ack: ack, serial: req.serial, source: req.destination, destination: req.source,
                    deviceType: req.deviceType.rawValue, port: req.port, card: req.card,
                    opcode: req.opcode.rawValue, address: req.address, data: data)
        }

        switch (req.opcode, req.deviceType) {
        case (.read, .sender):
            guard let d = senderRegister(req.address, Int(req.readLength)) else { return reply(1) }
            return reply(0, d)
        case (.read, .receivingCard):
            if Date() < cardsBusyUntil { return nil }
            if req.address == HealthRegister.cardMonitor, req.readLength == HealthRegister.cardMonitorLength {
                // A missing card: the sender answers with ack 1 (timeout) after its own wait (Guess:
                // this is what AckResults.timeout suggests real senders do).
                guard cardPresent(port: Int(req.port), card: Int(req.card)) else { return reply(HealthRegister.ackTimeout, []) }
                if faults.noMonitorBlock { return reply(HealthRegister.ackUnknownCommand, []) }
                return reply(0, cardMonitorBlock(port: Int(req.port), card: Int(req.card)))
            }
            if req.address == ControlRegister.cardParameterBlock, req.readLength == ControlRegister.cardParameterBlockLength {
                guard Int(req.port) < ports else { return reply(1) }
                return reply(0, [UInt8](repeating: 0, count: Int(req.readLength)))
            }
            if let d = cardWrites[CardKey(port: req.port, card: req.card, address: req.address)],
               d.count == Int(req.readLength) {
                return reply(0, d)
            }
            guard req.address == TGRegister.globalBrightness, req.readLength == 1,
                  let v = brightness[req.port] else { return reply(1) }
            return reply(0, [v])
        case (.write, .receivingCard):
            if req.address == TGRegister.globalBrightness, req.data.count == 1 {
                let targets: [UInt8] = req.port == TGAddress.broadcastPort ? Array(brightness.keys) : [req.port]
                guard targets.allSatisfy({ brightness[$0] != nil }) else { return reply(1) }
                for t in targets { brightness[t] = req.data[0] }
            } else if req.address == MappingRegister.recalculate {
                guard req.data == [MappingRegister.recalculateValue] else { return reply(1) }
                recalculateCount += 1
            } else if req.address == ControlRegister.storeCardsToFlash {
                cardStoreCount += 1
                flashCardWrites = cardWrites
                flashBrightness = brightness
                cardsBusyUntil = Date().addingTimeInterval(cardStoreBusy)
            } else {
                if req.port != TGAddress.broadcastPort && Int(req.port) >= ports { return reply(1) }
                cardWrites[CardKey(port: req.port, card: req.card, address: req.address)] = req.data
                otherWrites[req.address] = req.data
            }
            return reply()
        case (.write, .sender):
            otherWrites[req.address] = req.data
            if req.address == ControlRegister.saveSender {
                senderSaveCount += 1
                flashSenderMemory = senderMemory
            }
            if Self.isMappingMemory(req.address) {
                for (i, b) in req.data.enumerated() { senderMemory[req.address &+ UInt32(i)] = b }
            }
            return silent ? nil : reply()
        }
    }

    // MARK: Health (call with the lock held)

    private func configuredCards(_ port: Int) -> Int {
        let a = MappingRegister.cardCount(port)
        return Int(senderMemory[a] ?? 0) | Int(senderMemory[a + 1] ?? 0) << 8
    }

    private func cardPresent(port: Int, card: Int) -> Bool {
        guard port < ports, card < configuredCards(port), faults.linkDownPort != port else { return false }
        if let b = faults.breakPort, b == port, card >= faults.breakAfter { return false }
        return true
    }

    private func linkUp(_ port: Int) -> Bool {
        guard configuredCards(port) > 0, faults.linkDownPort != port else { return false }
        if let b = faults.breakPort, b == port, faults.breakAfter == 0 { return false }
        return true
    }

    /// Live status bytes laid over sender memory: link bits, input signal, frame time (60 Hz).
    private func statusByte(_ a: UInt32) -> UInt8? {
        let off = Int(a) - Int(HealthRegister.senderStatus)
        if let g = HealthRegister.linkByteOffsets.firstIndex(of: off) {
            var nib: UInt8 = 0
            for bit in 0..<4 where linkUp(g * 4 + bit) { nib |= 1 << UInt8(bit) }
            return nib
        }
        switch a {
        case HealthRegister.inputSignal: return faults.noSignal ? 0 : 1
        case HealthRegister.inputFrameTime: return UInt8(16667 & 0xFF)
        case HealthRegister.inputFrameTime + 1: return UInt8(16667 >> 8)
        default: return nil
        }
    }

    private func cardMonitorBlock(port: Int, card: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(HealthRegister.cardMonitorLength))
        let hot = faults.hotPort == port && faults.hotIndex == card
        b[0] = 0x80                                     // temperature valid, positive
        b[1] = UInt8(2 * (hot ? 85 : 33 + port % 8))    // 0.5 °C steps
        b[2] = 0x80 | 40                                // 40 % humidity
        b[3] = 0x80 | 50                                // 5.0 V
        return b
    }

    /// Sender address ranges the sim keeps as plain memory (reads of unwritten bytes give 0).
    static func isMappingMemory(_ a: UInt32) -> Bool {
        (0x0200_0000...0x0200_01FF).contains(a) || (0x0300_0000...0x0300_FFFF).contains(a)
            || (0x0310_0000...0x0310_03FF).contains(a)
    }

    /// Reads sender memory written by mapping sends (for tests).
    public func memory(_ address: UInt32, _ length: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return (0..<length).map { senderMemory[address &+ UInt32($0)] ?? 0 }
    }

    private func senderRegister(_ a: UInt32, _ len: Int) -> [UInt8]? {
        switch (a, len) {
        case (TGRegister.modelID, 2): return [UInt8(model.id & 0xFF), UInt8(model.id >> 8)]
        case (TGRegister.serialNumber, 8): return serialNumber
        case (TGRegister.maxPacketFlag, 1): return [TGRegister.validMarker]
        case (TGRegister.maxPacketSize, 2): return [UInt8(maxPacketSize & 0xFF), UInt8(maxPacketSize >> 8)]
        case (TGRegister.nameBlock, Int(TGRegister.nameBlockLength)):
            var b = [UInt8](repeating: 0, count: Int(TGRegister.nameBlockLength))
            b[0] = TGRegister.validMarker
            let n = Array(name.utf8.prefix(Int(TGRegister.nameBlockLength) - 18))
            b[16] = 0; b[17] = UInt8(n.count)
            for (i, c) in n.enumerated() { b[18 + i] = c }
            return b
        default:
            guard Self.isMappingMemory(a), len > 0 else { return nil }
            return (0..<len).map { i in
                let addr = a &+ UInt32(i)
                return statusByte(addr) ?? senderMemory[addr] ?? 0
            }
        }
    }

    /// Feeds raw bytes from a connection and returns the bytes to send back.
    public func process(_ parser: inout TGStreamParser, incoming: [UInt8]) -> [UInt8] {
        parser.append(incoming)
        var out: [UInt8] = []
        while let p = parser.next() {
            guard let req = TGRequest.decode(p) else { continue }
            if let r = handle(req) { out += r.encode() }
        }
        return out
    }
}

/// A transport that talks straight to a SimulatedDevice in memory (for tests and demo mode).
public final class LoopbackTransport: ByteTransport {
    public let device: SimulatedDevice
    private var parser = TGStreamParser(kind: .requests)
    private var pending: [UInt8] = []
    public private(set) var isOpen = false
    public var label: String { "Demo device (\(device.model.name))" }

    public init(device: SimulatedDevice) { self.device = device }
    public func open() throws { isOpen = true }
    public func close() { isOpen = false }
    public func write(_ bytes: [UInt8]) throws {
        guard isOpen else { throw NovaError.notConnected }
        pending += device.process(&parser, incoming: bytes)
    }
    public func read(timeout: TimeInterval) throws -> [UInt8] {
        guard isOpen else { throw NovaError.notConnected }
        if pending.isEmpty { Thread.sleep(forTimeInterval: min(timeout, 0.01)); return [] }
        defer { pending.removeAll() }
        return pending
    }
}
