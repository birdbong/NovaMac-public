import Foundation

// MARK: - Registers for saving and screen control
//
// Addresses confirmed with REA from AddressMapping..cctor (Nova.Equipment.Protocol.TGProtocol.dll,
// sha256 54e60e22…): ParameterStore2SpiFlashAddr token 0x040002cc (IL 5095), KillModeAddr 0x04000422
// (IL 7843), SelfTestModeAddr 0x04000427 (IL 7882), LockModeAddr 0x04000429 (IL 7898); each 1 byte.
// TestMode values confirmed with REA (Constant table, Nova.LCT.GigabitSystem.ProtocolEnum.dll).
// Sequences and device types come from the decompiled code (ILSpy) and are noted where used.

public enum ControlRegister {
    /// Sender: save its settings (including the screen mapping) to its own flash. Write [0].
    public static let saveSender: UInt32 = 0x0100_0001
    /// Receiving cards: store their parameters (size, brightness …) to flash. Write [0].
    public static let storeCardsToFlash: UInt32 = 0x0100_0011
    /// Receiving card: 0 = normal, 255 = black ("kill").
    public static let blackout: UInt32 = 0x0200_0100
    /// Receiving card: built-in test pattern (TestPattern).
    public static let testPattern: UInt32 = 0x0200_0101
    /// Receiving card: 0 = normal, 255 = freeze ("lock").
    public static let freeze: UInt32 = 0x0200_0102
    /// Receiving card parameter block NovaLCT reads (256 bytes) to see whether a card store has finished.
    public static let cardParameterBlock: UInt32 = 0x0200_0100
    public static let cardParameterBlockLength: UInt16 = 256

    /// NovaLCT special-packet IDs put in byte 11 (SpecialPackID.SAVE_PARAMS_ID; the status read uses 9).
    public static let saveParamsID: UInt8 = 6
    public static let statusReadID: UInt8 = 9
    /// Timeouts and waits NovaLCT uses (CommandTimeOut / SpecialPackTimeOut).
    public static let saveSenderTimeout: TimeInterval = 10
    public static let saveSenderSettle: TimeInterval = 3
    public static let storeCardsTimeout: TimeInterval = 3
    /// NovaLCT.exe.config SolidifyScanBordCardTimeBase = 120: wait (cabinet pixels × 120 / 1024) ms.
    public static let storeTimeBase = 120
}

/// The receiving card's built-in test patterns (NovaLCT's TestMode enum).
public enum TestPattern: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case normal = 0          // Reserved1_Mode: show the video input
    case red = 2, green = 3, blue = 4, white = 5
    case horizontalLines = 6, verticalLines = 7, diagonalLines = 8
    case grayRamp = 9, aging = 10

    public var id: UInt8 { rawValue }
    public var label: String {
        switch self {
        case .normal: return "Video (normal)"
        case .red: return "Red"
        case .green: return "Green"
        case .blue: return "Blue"
        case .white: return "White"
        case .horizontalLines: return "Horizontal lines"
        case .verticalLines: return "Vertical lines"
        case .diagonalLines: return "Diagonal lines"
        case .grayRamp: return "Gray ramp"
        case .aging: return "Aging (cycle)"
        }
    }
    /// The value NovaLCT writes just before Reserved1 when going back to normal (Reserved2_Mode).
    static let normalPrefix: UInt8 = 1
}

public extension NovaClient {
    // MARK: Screen control (all live, not saved)

    /// Writes one byte to a receiving-card control register on a port (card 0xFFFF = every card on it).
    private func cardControl(_ address: UInt32, _ value: UInt8, sender: UInt8, port: UInt8, card: UInt16) throws {
        try writeRegister(address, data: [value], sender: sender, deviceType: .receivingCard, port: port, card: card)
    }

    /// Shows a test pattern on one port (or one card on it). For `.normal` NovaLCT first writes
    /// Reserved2 (1), then Reserved1 (0); after any pattern it clears freeze and black
    /// (UC_SceeenControlOperate.SendSelfTestModeData / crystalButton_SelfTest_Click).
    func setTestPattern(_ p: TestPattern, sender: UInt8, port: UInt8, card: UInt16 = TGAddress.broadcastCard) throws {
        if p == .normal {
            try cardControl(ControlRegister.testPattern, TestPattern.normalPrefix, sender: sender, port: port, card: card)
        }
        try cardControl(ControlRegister.testPattern, p.rawValue, sender: sender, port: port, card: card)
        Thread.sleep(forTimeInterval: 0.03)
        try cardControl(ControlRegister.freeze, 0, sender: sender, port: port, card: card)
        try cardControl(ControlRegister.blackout, 0, sender: sender, port: port, card: card)
    }

    func setBlackout(_ on: Bool, sender: UInt8, port: UInt8, card: UInt16 = TGAddress.broadcastCard) throws {
        try cardControl(ControlRegister.blackout, on ? 255 : 0, sender: sender, port: port, card: card)
    }

    func setFreeze(_ on: Bool, sender: UInt8, port: UInt8, card: UInt16 = TGAddress.broadcastCard) throws {
        try cardControl(ControlRegister.freeze, on ? 255 : 0, sender: sender, port: port, card: card)
    }

    /// NovaLCT's Normal button: unfreeze, video instead of test pattern, unblack.
    func setNormal(sender: UInt8, port: UInt8, card: UInt16 = TGAddress.broadcastCard) throws {
        try cardControl(ControlRegister.freeze, 0, sender: sender, port: port, card: card)
        try cardControl(ControlRegister.testPattern, TestPattern.normalPrefix, sender: sender, port: port, card: card)
        try cardControl(ControlRegister.testPattern, TestPattern.normal.rawValue, sender: sender, port: port, card: card)
        try cardControl(ControlRegister.blackout, 0, sender: sender, port: port, card: card)
    }

    /// Runs `body` for each port and collects errors instead of stopping at the first one.
    func eachPort(_ ports: [UInt8], _ body: (UInt8) throws -> Void) -> [PortResult] {
        ports.map { p in
            do { try body(p); return PortResult(port: p, error: nil) }
            catch let e as NovaError { return PortResult(port: p, error: e) }
            catch { return PortResult(port: p, error: .transport("\(error)")) }
        }
    }

    // MARK: Saving

    struct SaveReport: Sendable {
        public var senderSaved = false
        public var cardsStored = false
        /// The status read after the card store answered (the cards are done writing).
        public var cardsConfirmed = false
        public var notes: [String] = []
    }

    /// Saves to flash so changes survive a power cycle, following NovaLCT's
    /// Form_LEDScreenConfig.SendSaveParams:
    /// 1. Sender: 0x01000001 <- [0], device type 0, byte 11 = 6, 10 s timeout, then 3 s wait.
    /// 2. Receiving cards: 0x01000011 <- [0], device type 1, port/card broadcast, byte 11 = 6, then wait
    ///    (cabinet pixels × 120 / 1024) ms and read the card parameter block on `checkPort` until it
    ///    answers (UC_MannualAdjust's check after a store).
    /// Differences: NovaLCT sends steps 1–2 to sender 0xFF; this targets one sender. NovaLCT also
    /// saves redundancy info, its own screen description blob, distributor boxes (device type 3) and a
    /// 3D emitter flag (device type 4); none of those are sent here.
    func saveToFlash(sender: UInt8, saveSender: Bool = true, storeCards: Bool = true,
                     cabinetPixels: Int, checkPort: UInt8?, ports: [UInt8],
                     senderSettle: TimeInterval = ControlRegister.saveSenderSettle,
                     progress: ((String) -> Void)? = nil) throws -> SaveReport {
        var r = SaveReport()
        if storeCards && !ports.isEmpty {
            // Never bake a test pattern, black or freeze into the cards' flash.
            progress?("Returning outputs to normal")
            let failed = eachPort(ports) { try setNormal(sender: sender, port: $0) }.filter { $0.error != nil }
            if !failed.isEmpty { r.notes.append("Couldn't set \(failed.count) outputs to normal before saving") }
        }
        if saveSender {
            progress?("Saving sender settings")
            var req = TGRequest.write(serial: nextSerial(), destination: sender, deviceType: .sender,
                                      address: ControlRegister.saveSender, data: [0])
            req.reserved = ControlRegister.saveParamsID
            guard let reply = try send(req, timeout: ControlRegister.saveSenderTimeout) else { throw NovaError.timeout }
            guard reply.isSuccess else { throw NovaError.stepFailed("Save sender", "\(NovaError.nack(reply.ack))") }
            r.senderSaved = true
            progress?("Waiting for the sender to finish")
            Thread.sleep(forTimeInterval: senderSettle)
        }
        if storeCards {
            progress?("Saving receiving cards")
            var req = TGRequest.write(serial: nextSerial(), destination: sender, deviceType: .receivingCard,
                                      port: TGAddress.broadcastPort, card: TGAddress.broadcastCard,
                                      address: ControlRegister.storeCardsToFlash, data: [0])
            req.reserved = ControlRegister.saveParamsID
            guard let reply = try send(req, timeout: ControlRegister.storeCardsTimeout) else { throw NovaError.timeout }
            guard reply.isSuccess else { throw NovaError.stepFailed("Save receiving cards", "\(NovaError.nack(reply.ack))") }
            r.cardsStored = true
            let wait = Double(max(cabinetPixels, 1) * ControlRegister.storeTimeBase / 1024) / 1000
            progress?("Waiting for the cards to write their flash")
            Thread.sleep(forTimeInterval: max(0.2, wait))
            if let port = checkPort {
                let attempts = max(10, Int(wait / 0.5))
                for _ in 0..<attempts {
                    var q = TGRequest.read(serial: nextSerial(), destination: sender, deviceType: .receivingCard,
                                           port: port, card: 0, address: ControlRegister.cardParameterBlock,
                                           length: ControlRegister.cardParameterBlockLength)
                    q.reserved = ControlRegister.statusReadID
                    if let rep = try? send(q, timeout: 3), rep.isSuccess { r.cardsConfirmed = true; break }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                if !r.cardsConfirmed { r.notes.append("Card 1 on output \(Int(port) + 1) didn't answer after the save") }
            } else {
                r.notes.append("No wired output to check the card save on")
            }
        }
        log(.note, "Save to flash on sender \(sender): sender \(r.senderSaved), cards \(r.cardsStored), confirmed \(r.cardsConfirmed)")
        return r
    }
}
