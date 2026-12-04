import Foundation

// MARK: - Show files: every processor in a rig, its link, mapping and brightness

public enum LinkKind: String, Codable, CaseIterable, Sendable {
    case network, serial, demo
}

/// How to reach one processor.
public struct ConnectionSpec: Codable, Equatable, Hashable, Sendable {
    public var kind: LinkKind
    public var host: String
    public var tcpPort: UInt16
    public var serialPath: String
    public var demoModelID: UInt16

    public init(kind: LinkKind = .network, host: String = "", tcpPort: UInt16 = 5200,
                serialPath: String = "", demoModelID: UInt16 = 0x1103) {
        self.kind = kind; self.host = host; self.tcpPort = tcpPort
        self.serialPath = serialPath; self.demoModelID = demoModelID
    }

    /// Processors with the same key share one connection (cascaded senders on one link).
    /// Demo links never share: each demo entry is its own pretend processor.
    public func key(for id: UUID) -> String {
        switch kind {
        case .network: return "tcp://\(host.trimmingCharacters(in: .whitespaces)):\(tcpPort)"
        case .serial: return "serial://\(serialPath)"
        case .demo: return "demo://\(id.uuidString)"
        }
    }

    public var summary: String {
        switch kind {
        case .network: return host.isEmpty ? "Network (no IP yet)" : "\(host):\(tcpPort)"
        case .serial: return serialPath.isEmpty ? "USB serial (no port yet)" : serialPath.replacingOccurrences(of: "/dev/", with: "")
        case .demo: return "Demo \(NovaModel(id: demoModelID).name)"
        }
    }

    /// Parses "host:IP[:PORT]", "serial:/dev/…" or "demo:mctrl4k|vx1000" (used by novactl).
    public static func parse(_ s: String) -> ConnectionSpec? {
        if s.hasPrefix("host:") {
            let parts = s.dropFirst(5).split(separator: ":")
            guard let h = parts.first else { return nil }
            let port = parts.count > 1 ? UInt16(parts[1]) ?? 5200 : 5200
            return ConnectionSpec(kind: .network, host: String(h), tcpPort: port)
        }
        if s.hasPrefix("serial:") { return ConnectionSpec(kind: .serial, serialPath: String(s.dropFirst(7))) }
        if s.hasPrefix("demo:") {
            return ConnectionSpec(kind: .demo, demoModelID: s.dropFirst(5).lowercased() == "vx1000" ? 0x620C : 0x1103)
        }
        return nil
    }

    public func makeTransport() -> ByteTransport {
        switch kind {
        case .network: return TCPTransport(host: host.trimmingCharacters(in: .whitespaces), port: tcpPort)
        case .serial: return SerialTransport(path: serialPath)
        case .demo: return LoopbackTransport(device: demoModelID == 0x620C ? .vx1000() : .mctrl4k())
        }
    }
}

/// One processor in a show.
public struct RigProcessor: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var connection: ConnectionSpec
    /// Which sender on that link (0 unless processors are cascaded).
    public var senderIndex: UInt8
    /// Model to design for, and to expect when connecting.
    public var modelID: UInt16
    /// Serial number seen last time, to catch plugging into the wrong box. Empty = not checked.
    public var expectedSerial: String
    public var layout: ScreenLayout
    /// Global brightness 0–255 to send with the show. nil = leave it alone.
    public var brightness: UInt8?
    /// Where this wall sits in the combined picture, in pixels. Only for display.
    public var stageX: Int
    public var stageY: Int

    public init(id: UUID = UUID(), name: String, connection: ConnectionSpec = ConnectionSpec(), senderIndex: UInt8 = 0,
                modelID: UInt16 = 0x1103, expectedSerial: String = "", layout: ScreenLayout = ScreenLayout(),
                brightness: UInt8? = nil, stageX: Int = 0, stageY: Int = 0) {
        self.id = id; self.name = name; self.connection = connection; self.senderIndex = senderIndex
        self.modelID = modelID; self.expectedSerial = expectedSerial; self.layout = layout
        self.brightness = brightness; self.stageX = stageX; self.stageY = stageY
    }

    public var model: NovaModel { NovaModel(id: modelID) }
    public var portCount: Int { min(model.ports ?? MappingRegister.maxPorts, MappingRegister.maxPorts) }
    /// Outputs with cabinets on them.
    public var wiredPorts: [UInt8] { layout.chains.filter { !$0.cells.isEmpty }.map { UInt8($0.port) }.sorted() }
}

public struct ShowFile: Codable, Equatable, Sendable {
    public var format: String = "novamac-show"
    public var version: Int = 1
    public var name: String
    public var notes: String
    public var processors: [RigProcessor]

    public init(name: String = "New show", notes: String = "", processors: [RigProcessor] = []) {
        self.name = name; self.notes = notes; self.processors = processors
    }

    /// A starting show for typical rigs: one MCTRL4K and one VX1000 side by side.
    public static func starter() -> ShowFile {
        let a = RigProcessor(name: "MCTRL4K", modelID: 0x1103, layout: ScreenLayout(name: "MCTRL4K wall"))
        var b = RigProcessor(name: "VX1000", modelID: 0x620C, layout: ScreenLayout(name: "VX1000 wall"))
        b.stageX = a.layout.widthPixels + a.layout.cabinetWidth
        return ShowFile(name: "New show", processors: [a, b])
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }

    /// Reads a show file. A plain single-wall layout file (from NovaMac 0.2) becomes a one-processor show.
    public static func decode(_ data: Data) throws -> ShowFile {
        let d = JSONDecoder()
        if let s = try? d.decode(ShowFile.self, from: data), s.format == "novamac-show" { return s }
        let layout = try d.decode(ScreenLayout.self, from: data)
        return ShowFile(name: layout.name, processors: [RigProcessor(name: layout.name, senderIndex: layout.senderIndex, layout: layout)])
    }

    /// Where a new processor's wall should go in the combined picture: right of everything else.
    public func nextStagePosition(gap: Int = 64) -> (x: Int, y: Int) {
        guard let right = processors.map({ $0.stageX + $0.layout.widthPixels }).max() else { return (0, 0) }
        return (right + gap, 0)
    }
}

// MARK: - Checks and per-processor operations

public struct IdentityCheck: Sendable, Equatable {
    public var problems: [String]
    public var ok: Bool { problems.isEmpty }
}

public extension RigProcessor {
    /// Compares what answered with what the show expects.
    func check(_ id: DeviceIdentity) -> IdentityCheck {
        var p: [String] = []
        if id.model.id != modelID {
            p.append("\(name): expected \(model.name), but \(id.model.name) answered")
        }
        if !expectedSerial.isEmpty, !id.serialNumber.isEmpty, id.serialNumber != expectedSerial {
            p.append("\(name): serial number is \(id.serialNumber), the show expects \(expectedSerial)")
        }
        return IdentityCheck(problems: p)
    }
}

public extension NovaClient {
    struct ShowSendResult: Sendable {
        public var mappingSent = false
        public var brightnessPorts = 0
        public var brightnessFailures: [PortResult] = []
        public var save: SaveReport?
    }

    /// Sends one processor's part of a show: mapping, then brightness on its wired outputs, then
    /// (optionally) saves to flash.
    func sendShowProcessor(_ p: RigProcessor, identity: DeviceIdentity, save: Bool, settleTime: TimeInterval = MappingRegister.recalculateWait,
                           senderSettle: TimeInterval = ControlRegister.saveSenderSettle,
                           progress: ((String) -> Void)? = nil, shouldCancel: (() -> Bool)? = nil) throws -> ShowSendResult {
        var r = ShowSendResult()
        var layout = p.layout
        layout.senderIndex = p.senderIndex
        let portCount = min(identity.model.ports ?? p.portCount, MappingRegister.maxPorts)
        let steps = MappingPlan(layout: layout).steps(model: identity.model, portCount: portCount, settleTime: settleTime)
        try sendMapping(steps, partSize: identity.maxPacketSize, progress: { progress?("\(p.name): \($0.label)") },
                        shouldCancel: shouldCancel)
        r.mappingSent = true
        if let b = p.brightness, !p.wiredPorts.isEmpty {
            progress?("\(p.name): brightness")
            let res = setBrightness(b, sender: p.senderIndex, ports: p.wiredPorts)
            r.brightnessPorts = res.filter { $0.error == nil }.count
            r.brightnessFailures = res.filter { $0.error != nil }
        }
        if save {
            r.save = try saveToFlash(sender: p.senderIndex, cabinetPixels: p.layout.cabinetWidth * p.layout.cabinetHeight,
                                     checkPort: p.wiredPorts.first, ports: p.wiredPorts, senderSettle: senderSettle,
                                     progress: { progress?("\(p.name): \($0)") })
        }
        return r
    }

    /// Reads one processor's mapping and brightness back into its show entry.
    /// Returns nil for the layout when the positions don't fit a grid.
    func readShowProcessor(_ p: RigProcessor, identity: DeviceIdentity) throws -> (layout: ScreenLayout?, brightness: UInt8?, readback: MappingReadback) {
        let portCount = min(identity.model.ports ?? p.portCount, MappingRegister.maxPorts)
        let back = try readMapping(sender: p.senderIndex, portCount: portCount, partSize: identity.maxPacketSize)
        let w = back.cardWidth ?? p.layout.cabinetWidth, h = back.cardHeight ?? p.layout.cabinetHeight
        var layout = back.toLayout(cabinetWidth: w, cabinetHeight: h, name: p.layout.name)
        layout?.senderIndex = p.senderIndex
        var bright: UInt8?
        if let first = back.ports.first(where: { $0.cardCount > 0 }) {
            bright = try? readBrightness(sender: p.senderIndex, port: UInt8(first.port))
        }
        return (layout, bright, back)
    }
}
