import Foundation

public extension NovaClient {
    // MARK: Large transfers

    /// Writes a block in parts of `partSize` data bytes, waiting for each ack.
    /// Part i goes to `address + i * partSize`, the way NovaLCT's server splits a write
    /// (LCTServerStub.WritePart / PackageBase.GetPartInfo, MaxPartSize = MaxCommuPackageSize).
    func writeBlock(_ address: UInt32, data: [UInt8], partSize: Int, sender: UInt8 = 0,
                    deviceType: TGDeviceType = .sender, port: UInt8 = 0, card: UInt16 = 0,
                    reserved: UInt8 = 0, timeout: TimeInterval = NovaClient.defaultTimeout) throws {
        let size = max(1, partSize)
        var offset = 0
        repeat {
            let end = min(offset + size, data.count)
            var req = TGRequest.write(serial: nextSerial(), destination: sender, deviceType: deviceType,
                                      port: port, card: card, address: address &+ UInt32(offset),
                                      data: Array(data[offset..<end]))
            req.reserved = reserved
            guard let reply = try send(req, timeout: timeout) else { throw NovaError.timeout }
            guard reply.isSuccess else { throw NovaError.nack(reply.ack) }
            offset = end
        } while offset < data.count
    }

    /// Reads a block in parts of `partSize` bytes.
    func readBlock(_ address: UInt32, length: Int, partSize: Int, sender: UInt8 = 0,
                   deviceType: TGDeviceType = .sender, port: UInt8 = 0, card: UInt16 = 0,
                   timeout: TimeInterval = NovaClient.defaultTimeout) throws -> [UInt8] {
        let size = max(1, partSize)
        var out: [UInt8] = []
        out.reserveCapacity(length)
        while out.count < length {
            let n = min(size, length - out.count)
            out += try readRegister(address &+ UInt32(out.count), length: UInt16(n), sender: sender,
                                    deviceType: deviceType, port: port, card: card, timeout: timeout)
        }
        return out
    }

    // MARK: Screen mapping

    struct MappingProgress: Sendable {
        public let done: Int
        public let total: Int
        public let label: String
    }

    /// Runs a mapping send. Stops at the first failed write and throws, saying which step failed.
    /// `shouldCancel` is checked between steps.
    func sendMapping(_ steps: [MappingStep], partSize: Int,
                     progress: ((MappingProgress) -> Void)? = nil,
                     shouldCancel: (() -> Bool)? = nil) throws {
        log(.note, "Sending screen mapping: \(steps.count) steps, \(partSize)-byte parts. Not saved to flash.")
        for (i, step) in steps.enumerated() {
            if shouldCancel?() == true { throw NovaError.cancelled }
            progress?(MappingProgress(done: i, total: steps.count, label: step.label))
            switch step.kind {
            case .pause(let t):
                Thread.sleep(forTimeInterval: t)
            case let .write(dest, dt, port, card, address, data, reserved, timeout):
                do {
                    try writeBlock(address, data: data, partSize: partSize, sender: dest, deviceType: dt,
                                   port: port, card: card, reserved: reserved, timeout: timeout)
                } catch {
                    log(.note, "Mapping stopped at \"\(step.label)\": \(error)")
                    throw NovaError.stepFailed(step.label, "\(error)")
                }
            }
        }
        progress?(MappingProgress(done: steps.count, total: steps.count, label: "Done"))
        log(.note, "Screen mapping sent.")
    }

    /// Reads the mapping registers back from a sender: input window, then for each port its
    /// record, card count and the first `cardCount` entries of its position table.
    func readMapping(sender: UInt8, portCount: Int, partSize: Int,
                     progress: ((MappingProgress) -> Void)? = nil) throws -> MappingReadback {
        func u16(_ a: UInt32) throws -> Int {
            let b = try readRegister(a, length: 2, sender: sender)
            return Int(b[0]) | Int(b[1]) << 8
        }
        let total = portCount + 1
        progress?(MappingProgress(done: 0, total: total, label: "Input window"))
        let window = Rect16(x: try u16(MappingRegister.dviOffsetX), y: try u16(MappingRegister.dviOffsetY),
                            width: try u16(MappingRegister.dviWidth), height: try u16(MappingRegister.dviHeight))
        let real = (try? u16(MappingRegister.realDviWidth)) ?? window.width
        var ports: [PortReadback] = []
        for p in 0..<min(portCount, MappingRegister.maxPorts) {
            progress?(MappingProgress(done: p + 1, total: total, label: "Port \(p + 1)"))
            let rec = try readRegister(MappingRegister.portRecord(p), length: 9, sender: sender)
            func r(_ i: Int) -> Int { Int(rec[i]) | Int(rec[i + 1]) << 8 }
            let count = try u16(MappingRegister.cardCount(p))
            var positions: [PixelPoint] = []
            let n = min(count, MappingRegister.positionTableEntries)
            if n > 0 {
                let t = try readBlock(MappingRegister.positionTable(p), length: n * 4, partSize: partSize, sender: sender)
                for i in 0..<n {
                    positions.append(PixelPoint(x: Int(t[4 * i]) | Int(t[4 * i + 1]) << 8,
                                                y: Int(t[4 * i + 2]) | Int(t[4 * i + 3]) << 8))
                }
            }
            ports.append(PortReadback(port: p, masterByte: rec[0],
                                      region: Rect16(x: r(5), y: r(7), width: r(1), height: r(3)),
                                      cardCount: count, positions: positions))
        }
        // Cabinet size from the first card on the first wired port. NovaLCT reads card settings
        // as a bigger block; reading these two registers on their own is untested on hardware.
        var cw: Int?, ch: Int?
        if let first = ports.first(where: { $0.cardCount > 0 }) {
            func card16(_ a: UInt32) -> Int? {
                guard let b = try? readRegister(a, length: 2, sender: sender, deviceType: .receivingCard,
                                                port: UInt8(first.port), card: 0) else { return nil }
                let v = Int(b[0]) | Int(b[1]) << 8
                return v > 0 ? v : nil
            }
            cw = card16(MappingRegister.controlWidth)
            ch = card16(MappingRegister.controlHeight)
        }
        progress?(MappingProgress(done: total, total: total, label: "Done"))
        return MappingReadback(sender: sender, inputWindow: window, realWidth: real, ports: ports,
                               cardWidth: cw, cardHeight: ch)
    }
}
