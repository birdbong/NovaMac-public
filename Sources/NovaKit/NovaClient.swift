import Foundation

public struct PacketLogEntry: Sendable {
    public enum Direction: String, Sendable { case tx = "TX", rx = "RX", note = "--" }
    public let time: Date
    public let direction: Direction
    public let text: String
}

/// Talks the TG protocol to one connection (serial port or TCP socket).
/// One request at a time; replies are matched by serial number.
/// Not thread-safe by design: call it from one queue.
public final class NovaClient {
    public let transport: ByteTransport
    /// Called for every packet sent or received, for the log pane.
    public var onLog: ((PacketLogEntry) -> Void)?
    /// Skips the packet log, so background polling doesn't flood it. Set it only from the
    /// queue that does this client's I/O.
    public var logMuted = false
    /// Timeout NovaLCT uses for simple sender commands.
    public static let defaultTimeout: TimeInterval = 1.0

    private var parser = TGStreamParser(kind: .replies)
    private var serialGen = SystemRandomNumberGenerator()

    public init(transport: ByteTransport) { self.transport = transport }

    public var isOpen: Bool { transport.isOpen }

    public func open() throws {
        try transport.open()
        parser = TGStreamParser(kind: .replies)
        log(.note, "Connected to \(transport.label)")
    }

    public func close() {
        if transport.isOpen { log(.note, "Disconnected from \(transport.label)") }
        transport.close()
    }

    // MARK: Low level

    /// Sends one request. Waits for the matching reply unless `expectReply` is false.
    @discardableResult
    public func send(_ request: TGRequest, expectReply: Bool = true,
                     timeout: TimeInterval = NovaClient.defaultTimeout) throws -> TGReply? {
        guard transport.isOpen else { throw NovaError.notConnected }
        let bytes = request.encode()
        log(.tx, describe(request) + "\n" + bytes.hex)
        try transport.write(bytes)
        guard expectReply else { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while let packet = parser.next() {
                guard let reply = TGReply.decode(packet) else { continue }
                log(.rx, describe(reply) + "\n" + packet.hex)
                if reply.serial == request.serial { return reply }
                log(.note, "Ignoring reply with serial \(reply.serial), waiting for \(request.serial)")
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { log(.note, "Timed out waiting for serial \(request.serial)"); throw NovaError.timeout }
            let chunk = try transport.read(timeout: remaining)
            if !chunk.isEmpty { parser.append(chunk) }
        }
    }

    public func nextSerial() -> UInt8 { UInt8.random(in: 0...254, using: &serialGen) }

    /// Reads `length` bytes from a register. Throws on timeout, NACK or short data.
    public func readRegister(_ address: UInt32, length: UInt16, sender: UInt8 = 0,
                             deviceType: TGDeviceType = .sender, port: UInt8 = 0, card: UInt16 = 0,
                             timeout: TimeInterval = NovaClient.defaultTimeout) throws -> [UInt8] {
        let req = TGRequest.read(serial: nextSerial(), destination: sender, deviceType: deviceType,
                                 port: port, card: card, address: address, length: length)
        guard let reply = try send(req, timeout: timeout) else { throw NovaError.timeout }
        guard reply.isSuccess else { throw NovaError.nack(reply.ack) }
        guard reply.data.count == Int(length) else {
            throw NovaError.badReply("asked for \(length) bytes, got \(reply.data.count)")
        }
        return reply.data
    }

    /// Writes bytes to a register and waits for the ack (NovaLCT's non-broadcast write).
    public func writeRegister(_ address: UInt32, data: [UInt8], sender: UInt8 = 0,
                              deviceType: TGDeviceType = .sender, port: UInt8 = 0, card: UInt16 = 0,
                              timeout: TimeInterval = NovaClient.defaultTimeout) throws {
        let req = TGRequest.write(serial: nextSerial(), destination: sender, deviceType: deviceType,
                                  port: port, card: card, address: address, data: data)
        guard let reply = try send(req, timeout: timeout) else { throw NovaError.timeout }
        guard reply.isSuccess else { throw NovaError.nack(reply.ack) }
    }

    // MARK: Handshake

    /// Broadcast "sort order" write NovaLCT sends before identifying devices
    /// (ArrangeAddress: dest 0xFF, 0x01000000 <- 0x00, no reply expected, then 100 ms pause).
    public func arrangeAddresses(times: Int = 1) throws {
        for _ in 0..<max(1, times) {
            let req = TGRequest.write(serial: nextSerial(), destination: TGAddress.broadcastSender,
                                      deviceType: .sender, address: TGRegister.sortOrder, data: [0x00])
            try send(req, expectReply: false)
            Thread.sleep(forTimeInterval: 0.1)
        }
        drain()
    }

    /// Identifies the sender at `index`, using NovaLCT's sequence (ReadEquipmentType + ReadMaxPackageSize).
    public func identify(senderIndex index: UInt8 = 0) throws -> DeviceIdentity {
        let idBytes = try readRegister(TGRegister.modelID, length: 2, sender: index)
        let model = NovaModel(id: UInt16(idBytes[0]) | UInt16(idBytes[1]) << 8)

        var sn = ""
        if let b = try? readRegister(TGRegister.serialNumber, length: 8, sender: index) {
            sn = b.map { String(format: "%02X", $0) }.joined()
        }

        var name = ""
        if model.id != TGRegister.modelWithoutNameBlock,
           let b = try? readRegister(TGRegister.nameBlock, length: TGRegister.nameBlockLength, sender: index),
           b.first == TGRegister.validMarker {
            name = Self.parseName(block: b)
        }

        var maxPacket = 256
        if let flag = try? readRegister(TGRegister.maxPacketFlag, length: 1, sender: index, timeout: 4),
           flag.first == TGRegister.validMarker,
           let v = try? readRegister(TGRegister.maxPacketSize, length: 2, sender: index, timeout: 4) {
            let n = Int(v[0]) | Int(v[1]) << 8
            maxPacket = n > 0 ? n : 256
        }
        log(.note, "Sender \(index): \(model.name), SN \(sn.isEmpty ? "?" : sn), name \"\(name)\", max packet \(maxPacket)")
        return DeviceIdentity(senderIndex: index, model: model, serialNumber: sn, name: name, maxPacketSize: maxPacket)
    }

    /// Name block parsing as NovaLCT does it. NovaLCT computes the length as
    /// `(b16 >> 8) | b17` on bytes, which leaves just byte 17. We copy that.
    public static func parseName(block b: [UInt8]) -> String {
        guard b.count >= 18 else { return "" }
        let length = (Int(b[16]) >> 8) | Int(b[17])
        let end = min(b.count, 18 + length)
        let raw = Array(b[18..<end])
        return String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
    }

    /// Identifies cascaded senders 0, 1, 2 ... until one does not answer.
    public func identifyAll(maxSenders: Int = 8) -> [DeviceIdentity] {
        var out: [DeviceIdentity] = []
        for i in 0..<maxSenders {
            guard let d = try? identify(senderIndex: UInt8(i)) else { break }
            out.append(d)
        }
        return out
    }

    // MARK: Brightness

    /// Reads global brightness (0-255) from the first receiving card on a port.
    public func readBrightness(sender: UInt8, port: UInt8, card: UInt16 = 0) throws -> UInt8 {
        let b = try readRegister(TGRegister.globalBrightness, length: 1, sender: sender,
                                 deviceType: .receivingCard, port: port, card: card)
        return b[0]
    }

    public struct PortResult: Sendable {
        public let port: UInt8
        public let error: NovaError?
    }

    /// Sets global brightness (0-255) on every receiving card of the given ports,
    /// one write per port with card index 0xFFFF, the way NovaLCT's brightness screen does it.
    /// Not saved to flash: the value is lost if the screen is power-cycled.
    public func setBrightness(_ value: UInt8, sender: UInt8, ports: [UInt8]) -> [PortResult] {
        ports.map { port in
            do {
                try writeRegister(TGRegister.globalBrightness, data: [value], sender: sender,
                                  deviceType: .receivingCard, port: port, card: TGAddress.broadcastCard)
                return PortResult(port: port, error: nil)
            } catch let e as NovaError {
                return PortResult(port: port, error: e)
            } catch {
                return PortResult(port: port, error: .transport("\(error)"))
            }
        }
    }

    // MARK: Helpers

    /// Throws away anything already waiting on the line.
    public func drain() {
        while let b = try? transport.read(timeout: 0.05), !b.isEmpty { parser.append(b) }
        while let p = parser.next() {
            if let r = TGReply.decode(p) { log(.rx, describe(r) + " (unsolicited)\n" + p.hex) }
        }
    }

    func log(_ d: PacketLogEntry.Direction, _ text: String) {
        guard !logMuted else { return }
        onLog?(PacketLogEntry(time: Date(), direction: d, text: text))
    }

    private func describe(_ r: TGRequest) -> String {
        let what = r.opcode == .read ? "READ \(r.readLength)B" : "WRITE \(r.data.count)B"
        let kind = r.deviceType == .sender ? "sender" : "rcv-card"
        return "\(what) @" + String(format: "0x%08X", r.address)
            + " sender \(r.destination) \(kind) port \(r.port) card \(r.card) serial \(r.serial)"
    }

    private func describe(_ r: TGReply) -> String {
        String(format: "REPLY ack 0x%02X @0x%08X %dB serial %d", r.ack, r.address, r.data.count, Int(r.serial))
    }
}
