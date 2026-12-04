import Foundation

/// Opcode byte at offset 10.
public enum TGOpcode: UInt8, Sendable {
    case read = 0
    case write = 1
}

/// Device type byte at offset 6.
public enum TGDeviceType: UInt8, Sendable {
    /// The sending device itself (MCTRL4K, VX1000 ...).
    case sender = 0
    /// Receiving cards behind an output port.
    case receivingCard = 1
}

public enum TGAddress {
    /// Source address the PC uses.
    public static let computer: UInt8 = 0xFE
    /// Broadcast values for destination, port and card index.
    public static let broadcastSender: UInt8 = 0xFF
    public static let broadcastPort: UInt8 = 0xFF
    public static let broadcastCard: UInt16 = 0xFFFF
}

/// A request from the PC to a device. Header 55 AA.
///
/// Layout (all little-endian):
///  0  2  header 55 AA
///  2  1  ack (0 in requests)
///  3  1  serial number, echoed in the reply
///  4  1  source (PC = 0xFE)
///  5  1  destination sender index (0xFF = broadcast)
///  6  1  device type (0 sender, 1 receiving card)
///  7  1  output port index
///  8  2  receiving card index
/// 10  1  opcode (0 read, 1 write)
/// 11  1  reserved
/// 12  2  register address low 16 bits
/// 14  2  register address high 16 bits
/// 16  2  length (read: bytes wanted, write: data length)
/// 18  n  data (writes only)
/// end 2  checksum
public struct TGRequest: Equatable, Sendable {
    public var serial: UInt8
    public var opcode: TGOpcode
    public var source: UInt8 = TGAddress.computer
    public var destination: UInt8
    public var deviceType: TGDeviceType
    public var port: UInt8
    public var card: UInt16
    public var address: UInt32
    /// For reads: number of bytes requested.
    public var readLength: UInt16
    /// For writes: payload.
    public var data: [UInt8]
    /// Byte 11. NovaLCT puts a special-packet ID here for a few commands (8 = recalculate).
    public var reserved: UInt8 = 0

    public static func read(serial: UInt8, destination: UInt8, deviceType: TGDeviceType = .sender,
                            port: UInt8 = 0, card: UInt16 = 0, address: UInt32, length: UInt16) -> TGRequest {
        TGRequest(serial: serial, opcode: .read, destination: destination, deviceType: deviceType,
                  port: port, card: card, address: address, readLength: length, data: [])
    }

    public static func write(serial: UInt8, destination: UInt8, deviceType: TGDeviceType = .sender,
                             port: UInt8 = 0, card: UInt16 = 0, address: UInt32, data: [UInt8]) -> TGRequest {
        TGRequest(serial: serial, opcode: .write, destination: destination, deviceType: deviceType,
                  port: port, card: card, address: address, readLength: 0, data: data)
    }

    public func encode() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 18)
        b[0] = 0x55; b[1] = 0xAA
        b[2] = 0
        b[3] = serial
        b[4] = source
        b[5] = destination
        b[6] = deviceType.rawValue
        b[7] = port
        b[8] = UInt8(card & 0xFF); b[9] = UInt8(card >> 8)
        b[10] = opcode.rawValue
        b[11] = reserved
        let low = UInt16(address & 0xFFFF), high = UInt16(address >> 16)
        b[12] = UInt8(low & 0xFF); b[13] = UInt8(low >> 8)
        b[14] = UInt8(high & 0xFF); b[15] = UInt8(high >> 8)
        switch opcode {
        case .read:
            b[16] = UInt8(readLength & 0xFF); b[17] = UInt8(readLength >> 8)
        case .write:
            let n = UInt16(data.count)
            b[16] = UInt8(n & 0xFF); b[17] = UInt8(n >> 8)
            b += data
        }
        let sum = TGChecksum.compute(b, from: 2, count: b.count - 2)
        b.append(UInt8(sum & 0xFF)); b.append(UInt8(sum >> 8))
        return b
    }

    /// Parses a request (used by the simulator). Returns nil on bad header or checksum.
    public static func decode(_ b: [UInt8]) -> TGRequest? {
        guard b.count >= 20, b[0] == 0x55, b[1] == 0xAA else { return nil }
        guard TGChecksum.verify(b) else { return nil }
        guard let op = TGOpcode(rawValue: b[10]), let dt = TGDeviceType(rawValue: b[6]) else { return nil }
        let len = UInt16(b[16]) | UInt16(b[17]) << 8
        let low = UInt32(b[12]) | UInt32(b[13]) << 8
        let high = UInt32(b[14]) | UInt32(b[15]) << 8
        var r = TGRequest(serial: b[3], opcode: op, source: b[4], destination: b[5], deviceType: dt,
                          port: b[7], card: UInt16(b[8]) | UInt16(b[9]) << 8,
                          address: high << 16 | low, readLength: 0, data: [], reserved: b[11])
        switch op {
        case .read: r.readLength = len
        case .write:
            guard b.count == 20 + Int(len) else { return nil }
            r.data = Array(b[18..<(18 + Int(len))])
        }
        return r
    }
}

/// A reply from a device. Header AA 55. Same layout as a request; bytes 16-17
/// always hold the data length and the data follows at 18.
public struct TGReply: Equatable, Sendable {
    public var ack: UInt8
    public var serial: UInt8
    public var source: UInt8
    public var destination: UInt8
    public var deviceType: UInt8
    public var port: UInt8
    public var card: UInt16
    public var opcode: UInt8
    public var address: UInt32
    public var data: [UInt8]

    /// NovaLCT treats ack 0 as success (ACK_SUC = 0).
    public var isSuccess: Bool { ack == 0 }

    public init(ack: UInt8, serial: UInt8, source: UInt8, destination: UInt8, deviceType: UInt8, port: UInt8,
                card: UInt16, opcode: UInt8, address: UInt32, data: [UInt8]) {
        self.ack = ack; self.serial = serial; self.source = source; self.destination = destination
        self.deviceType = deviceType; self.port = port; self.card = card; self.opcode = opcode
        self.address = address; self.data = data
    }

    public func encode() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 18)
        b[0] = 0xAA; b[1] = 0x55
        b[2] = ack; b[3] = serial; b[4] = source; b[5] = destination
        b[6] = deviceType; b[7] = port
        b[8] = UInt8(card & 0xFF); b[9] = UInt8(card >> 8)
        b[10] = opcode; b[11] = 0
        let low = UInt16(address & 0xFFFF), high = UInt16(address >> 16)
        b[12] = UInt8(low & 0xFF); b[13] = UInt8(low >> 8)
        b[14] = UInt8(high & 0xFF); b[15] = UInt8(high >> 8)
        let n = UInt16(data.count)
        b[16] = UInt8(n & 0xFF); b[17] = UInt8(n >> 8)
        b += data
        let sum = TGChecksum.compute(b, from: 2, count: b.count - 2)
        b.append(UInt8(sum & 0xFF)); b.append(UInt8(sum >> 8))
        return b
    }

    public static func decode(_ b: [UInt8]) -> TGReply? {
        guard b.count >= 20, b[0] == 0xAA, b[1] == 0x55 else { return nil }
        let len = Int(b[16]) | Int(b[17]) << 8
        guard b.count == 20 + len, TGChecksum.verify(b) else { return nil }
        let low = UInt32(b[12]) | UInt32(b[13]) << 8
        let high = UInt32(b[14]) | UInt32(b[15]) << 8
        return TGReply(ack: b[2], serial: b[3], source: b[4], destination: b[5], deviceType: b[6], port: b[7],
                       card: UInt16(b[8]) | UInt16(b[9]) << 8, opcode: b[10],
                       address: high << 16 | low, data: Array(b[18..<(18 + len)]))
    }
}

public enum TGChecksum {
    /// 0x5555 plus every byte in the range, kept to 16 bits.
    public static func compute(_ bytes: [UInt8], from start: Int, count: Int) -> UInt16 {
        var sum: UInt32 = 0x5555
        for i in start..<(start + count) { sum &+= UInt32(bytes[i]) }
        return UInt16(sum & 0xFFFF)
    }

    /// Checks a full packet: sum of bytes 2..<count-2 against the last two bytes.
    public static func verify(_ b: [UInt8]) -> Bool {
        guard b.count >= 4 else { return false }
        let expected = compute(b, from: 2, count: b.count - 4)
        let got = UInt16(b[b.count - 2]) | UInt16(b[b.count - 1]) << 8
        return expected == got
    }
}

/// Splits a byte stream into whole packets. Handles partial reads and junk bytes.
public struct TGStreamParser: Sendable {
    public enum Kind: Sendable { case replies, requests }
    private var buffer: [UInt8] = []
    private let kind: Kind
    /// Same cap NovaLCT uses to reject a bogus length field.
    public var maxDataLength = 64 * 1024

    public init(kind: Kind) { self.kind = kind }

    public mutating func append(_ bytes: [UInt8]) { buffer += bytes }

    /// Returns the next whole packet, or nil if more bytes are needed.
    public mutating func next() -> [UInt8]? {
        let h0: UInt8 = kind == .replies ? 0xAA : 0x55
        let h1: UInt8 = kind == .replies ? 0x55 : 0xAA
        while true {
            // Drop bytes until a header.
            guard let start = headerIndex(h0, h1) else {
                // Keep a trailing first header byte, it may be half of a header.
                if let last = buffer.last, last == h0 { buffer = [last] } else { buffer.removeAll() }
                return nil
            }
            if start > 0 { buffer.removeFirst(start) }
            guard buffer.count >= 20 else { return nil }
            let len16 = Int(buffer[16]) | Int(buffer[17]) << 8
            let total: Int
            switch kind {
            case .replies:
                guard len16 <= maxDataLength else { buffer.removeFirst(2); continue }
                total = 20 + len16
            case .requests:
                // Reads carry no data; writes carry len16 bytes.
                if buffer[10] == 0 { total = 20 }
                else if buffer[10] == 1 {
                    guard len16 <= maxDataLength else { buffer.removeFirst(2); continue }
                    total = 20 + len16
                } else { buffer.removeFirst(2); continue }
            }
            guard buffer.count >= total else { return nil }
            let packet = Array(buffer[0..<total])
            if TGChecksum.verify(packet) {
                buffer.removeFirst(total)
                return packet
            }
            // Bad checksum: skip this header and resync.
            buffer.removeFirst(2)
        }
    }

    private func headerIndex(_ a: UInt8, _ b: UInt8) -> Int? {
        guard buffer.count >= 2 else { return nil }
        for i in 0..<(buffer.count - 1) where buffer[i] == a && buffer[i + 1] == b { return i }
        return nil
    }
}

public extension Array where Element == UInt8 {
    var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}

public func parseHexBytes(_ s: String) -> [UInt8]? {
    let cleaned = s.replacingOccurrences(of: "0x", with: "").filter { !$0.isWhitespace && $0 != "," }
    guard cleaned.count % 2 == 0 else { return nil }
    var out: [UInt8] = []
    var i = cleaned.startIndex
    while i < cleaned.endIndex {
        let j = cleaned.index(i, offsetBy: 2)
        guard let v = UInt8(cleaned[i..<j], radix: 16) else { return nil }
        out.append(v); i = j
    }
    return out
}
