import Foundation

/// Register addresses confirmed from NovaLCT 5.9.3 with REA.
/// See the project notes (claude/novalct-5.9.3-pass1.md) for evidence IDs.
public enum TGRegister {
    /// Sender: model ID, 2 bytes.
    public static let modelID: UInt32 = 0x0000_0002
    /// Sender: 0xA8 here means the max-packet-size register below is valid.
    public static let maxPacketFlag: UInt32 = 0x0000_0006
    /// Sender: max packet size, 2 bytes.
    public static let maxPacketSize: UInt32 = 0x0000_0007
    /// Sender: serial number, 8 bytes.
    public static let serialNumber: UInt32 = 0x0000_0016
    /// Sender: name block, 88 bytes (byte 0 = 0xA8 when valid, name length at 16-17, UTF-8 name from 18).
    public static let nameBlock: UInt32 = 0x1400_0000
    public static let nameBlockLength: UInt16 = 88
    /// Broadcast write of one 0x00 byte: tells cascaded senders to number themselves.
    public static let sortOrder: UInt32 = 0x0100_0000
    /// Sender: save parameters to flash. Not used by this app yet.
    public static let saveSenderParameters: UInt32 = 0x0100_0001
    /// Receiving card: global brightness, 1 byte (0-255).
    public static let globalBrightness: UInt32 = 0x0200_0001
    /// Receiving card: red brightness, 1 byte. Not exposed yet (green/blue not confirmed).
    public static let redBrightness: UInt32 = 0x0200_0002

    /// The model ID NovaLCT skips the name read for.
    public static let modelWithoutNameBlock: UInt16 = 0x8101
    /// Marker byte NovaLCT checks for in the name block and max-packet flag.
    public static let validMarker: UInt8 = 0xA8
}

public struct NovaModel: Sendable, Equatable {
    public let id: UInt16
    public let name: String
    /// Output ports, from NovaLCT's GetPortNumber. nil when not known.
    public let ports: Int?

    /// Only the models this project has looked at. Others show as "Unknown".
    static let known: [UInt16: (String, Int?)] = [
        0x1103: ("MCTRL4K", 16),
        0x7109: ("MCTRL4K ViewPro", nil),
        0x620C: ("VX1000", 10),
        0x622B: ("VX1000 Pro", nil),
        0x6237: ("VX1000 Plus", nil),
    ]

    public init(id: UInt16) {
        self.id = id
        if let k = NovaModel.known[id] { name = k.0; ports = k.1 }
        else { name = String(format: "Unknown (0x%04X)", id); ports = nil }
    }
}

public struct DeviceIdentity: Sendable, Equatable {
    public var senderIndex: UInt8
    public var model: NovaModel
    public var serialNumber: String
    public var name: String
    public var maxPacketSize: Int
}
