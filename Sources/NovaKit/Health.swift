import Foundation

// MARK: - Registers for the health monitor
//
// Confirmed with REA (stsfld/stfld offsets plus byte reads, see project notes):
// - SenderPortLinkStatusAccessor..ctor (LEDConfigAccessor.dll 0919fe10…): SenderLinkAddress 0x02000000,
//   LinkStateLength 512, link bytes at 31, 159, 294, 295 (4 outputs each, low nibble).
// - AddressMapping..cctor: IsHasDVISignalAddr 0x02000017 (1 byte), DVI0FieldRateAddr 0x0200001C (2 bytes),
//   Scanner_AllMonitorDataAddr 0x0A000000 (82 bytes), temperature at +0/+1, humidity +2, voltage +3.
// How the values are used comes from NovaLCT's monitoring code (ILSpy): SenderPortLinkStatusAccessor,
// ReadSenderDviInfo (NovaMonitorManager) and TGProtocolParser.ParseMonitorDataByBytes.

public enum HealthRegister {
    /// Sender status block; link bits for outputs 0-15 are inside it.
    public static let senderStatus: UInt32 = 0x0200_0000
    public static let senderStatusLength = 512
    public static let linkByteOffsets = [31, 159, 294, 295]
    /// Sender: nonzero when the input has a signal.
    public static let inputSignal: UInt32 = 0x0200_0017
    /// Sender: input frame time in microseconds (refresh = 1,000,000 / value).
    public static let inputFrameTime: UInt32 = 0x0200_001C
    /// Receiving card: 82-byte monitoring block (temperature, humidity, voltage …).
    public static let cardMonitor: UInt32 = 0x0A00_0000
    public static let cardMonitorLength: UInt16 = 82

    /// Reply ack codes (AckResults in Nova.LCT.GigabitSystem.ProtocolEnum.dll, REA constants):
    /// 0 ok, 1 timeout (the receiving card didn't reply), 2 request CRC error, 3 reply CRC error,
    /// 4 unknown command, 255 invalid.
    public static let ackTimeout: UInt8 = 1
    public static let ackUnknownCommand: UInt8 = 4

    /// Link bits from the 512-byte sender block: up to 16 outputs.
    public static func links(from block: [UInt8], portCount: Int) -> [Bool] {
        var out: [Bool] = []
        for off in linkByteOffsets where off < block.count {
            let nibble = block[off] & 0x0F
            for bit in 0..<4 { out.append((nibble >> bit) & 1 == 1) }
        }
        return Array(out.prefix(portCount))
    }

    /// Temperature, humidity and voltage from a card's monitoring block, as NovaLCT decodes them:
    /// bit 7 = value valid; temperature = byte1 × 0.5 °C, negative when bit 0 of byte0 is set;
    /// humidity = low 7 bits of byte2 (%); voltage = low 7 bits of byte3 × 0.1 V.
    public static func decodeCard(_ b: [UInt8]) -> (temperature: Double?, humidity: Int?, voltage: Double?) {
        guard b.count >= 4 else { return (nil, nil, nil) }
        var t: Double?
        if b[0] & 0x80 == 0x80 {
            t = Double(b[1]) * 0.5
            if b[0] & 0x01 == 1 { t = -t! }
        }
        let h: Int? = b[2] & 0x80 == 0x80 ? Int(b[2] & 0x7F) : nil
        let v: Double? = b[3] & 0x80 == 0x80 ? Double(b[3] & 0x7F) * 0.1 : nil
        return (t, h, v)
    }
}

// MARK: - Snapshots

public struct CardHealth: Sendable, Equatable {
    public var index: Int
    /// The card replied (even if it had no monitoring data).
    public var answered: Bool
    public var temperature: Double?
    public var voltage: Double?
    public var humidity: Int?
}

public struct PortHealth: Sendable, Equatable {
    public var port: Int
    /// nil when the sender block couldn't be read.
    public var link: Bool?
    public var expected: Int
    public var cards: [CardHealth]
    public var answering: Int { cards.filter(\.answered).count }
    public var maxTemperature: Double? { cards.compactMap(\.temperature).max() }
    public var minVoltage: Double? { cards.compactMap(\.voltage).min() }
}

public struct ProcessorHealth: Sendable, Equatable {
    public var time: Date
    public var inputSignal: Bool?
    public var refreshHz: Double?
    public var ports: [PortHealth]
    public var expectedCards: Int { ports.reduce(0) { $0 + $1.expected } }
    public var answeringCards: Int { ports.reduce(0) { $0 + $1.answering } }
}

public extension NovaClient {
    /// How many cards each output is configured for (the mapping's card-count registers).
    func readCardCounts(sender: UInt8, portCount: Int) throws -> [Int: Int] {
        var out: [Int: Int] = [:]
        for p in 0..<min(portCount, MappingRegister.maxPorts) {
            let b = try readRegister(MappingRegister.cardCount(p), length: 2, sender: sender)
            let n = Int(b[0]) | Int(b[1]) << 8
            if n > 0 { out[p] = min(n, MappingRegister.positionTableEntries) }
        }
        return out
    }

    /// One health check: output links, input signal, and every expected card on outputs with a link.
    /// Throws when the sender itself doesn't answer. `cardTimeout` keeps a dead output from
    /// stalling the check (NovaLCT uses 1 s per read).
    func readHealth(sender: UInt8, expected: [Int: Int], portCount: Int, partSize: Int,
                    cardTimeout: TimeInterval = 0.3) throws -> ProcessorHealth {
        let block = try readBlock(HealthRegister.senderStatus, length: HealthRegister.senderStatusLength,
                                  partSize: partSize, sender: sender)
        let links = HealthRegister.links(from: block, portCount: portCount)
        let signal = (try? readRegister(HealthRegister.inputSignal, length: 1, sender: sender)).map { $0[0] != 0 }
        var refresh: Double?
        if let f = try? readRegister(HealthRegister.inputFrameTime, length: 2, sender: sender) {
            let us = Int(f[0]) | Int(f[1]) << 8
            if us > 0 { refresh = (1_000_000 / Double(us) * 10).rounded() / 10 }
        }
        var ports: [PortHealth] = []
        for p in 0..<portCount {
            let n = expected[p] ?? 0
            let link: Bool? = p < links.count ? links[p] : nil
            var cards: [CardHealth] = []
            for i in 0..<n {
                if link == false {
                    cards.append(CardHealth(index: i, answered: false))
                    continue
                }
                do {
                    let b = try readRegister(HealthRegister.cardMonitor, length: HealthRegister.cardMonitorLength,
                                             sender: sender, deviceType: .receivingCard, port: UInt8(p), card: UInt16(i),
                                             timeout: cardTimeout)
                    let v = HealthRegister.decodeCard(b)
                    cards.append(CardHealth(index: i, answered: true, temperature: v.temperature, voltage: v.voltage, humidity: v.humidity))
                } catch NovaError.nack(HealthRegister.ackUnknownCommand) {
                    // The card answered but doesn't know this block: present, no readings.
                    cards.append(CardHealth(index: i, answered: true))
                } catch {
                    // Includes ack 1: the sender says the card didn't reply.
                    cards.append(CardHealth(index: i, answered: false))
                }
            }
            if n > 0 || link == true { ports.append(PortHealth(port: p, link: link, expected: n, cards: cards)) }
        }
        return ProcessorHealth(time: Date(), inputSignal: signal, refreshHz: refresh, ports: ports)
    }
}

// MARK: - Turning snapshots into alarms

public struct HealthThresholds: Codable, Sendable, Equatable {
    /// Card temperature that raises a warning (°C). My default, not Novastar's.
    public var maxTemperature: Double = 70
    /// Card supply voltage below this raises a warning (V). My default.
    public var minVoltage: Double = 4.4
    /// A cabinet, link or signal has to fail this many checks in a row before it alarms.
    public var missesBeforeAlarm: Int = 2
    public init() {}
}

public struct HealthEvent: Identifiable, Sendable, Equatable {
    public enum Severity: String, Sendable { case alarm, warning, ok }
    public let id = UUID()
    public let time: Date
    public let processor: String
    public let severity: Severity
    public let message: String
    public init(time: Date = Date(), processor: String, severity: Severity, message: String) {
        self.time = time; self.processor = processor; self.severity = severity; self.message = message
    }
    public static func == (a: HealthEvent, b: HealthEvent) -> Bool { a.id == b.id }
}

/// A problem that is going on right now.
public struct HealthProblem: Sendable, Equatable, Hashable {
    public enum Kind: Hashable, Sendable {
        case unreachable
        case noSignal
        case linkDown(port: Int)
        case cabinetsMissing(port: Int)
        case hot(port: Int, index: Int)
        case lowVoltage(port: Int, index: Int)
    }
    public let kind: Kind
    public let severity: HealthEvent.Severity
    public let message: String
}

/// Keeps per-processor state between checks and reports what changed.
public final class HealthTracker {
    public var thresholds: HealthThresholds
    public private(set) var problems: [UUID: [HealthProblem]] = [:]
    /// Consecutive failed checks per (processor, key).
    private var misses: [UUID: [String: Int]] = [:]
    /// Cards counted missing per (processor, port) after debouncing.
    public private(set) var missingCards: [UUID: [Int: Set<Int>]] = [:]

    public init(thresholds: HealthThresholds = HealthThresholds()) { self.thresholds = thresholds }

    public func reset(_ id: UUID) {
        problems[id] = nil; misses[id] = nil; missingCards[id] = nil
    }

    /// Feeds one check (or the error from it) and returns the events it caused.
    public func ingest(id: UUID, name: String, layout: ScreenLayout?, result: Result<ProcessorHealth, Error>,
                       now: Date = Date()) -> [HealthEvent] {
        let before = problems[id] ?? []
        var current: [HealthProblem] = []
        var m = misses[id] ?? [:]
        let n = max(1, thresholds.missesBeforeAlarm)

        func debounced(_ key: String, failing: Bool) -> Bool {
            if failing { m[key, default: 0] += 1 } else { m[key] = 0 }
            return (m[key] ?? 0) >= n
        }
        // Already-active problems stay active until they pass a check (no flapping on one miss).
        func wasActive(_ k: HealthProblem.Kind) -> Bool { before.contains { $0.kind == k } }

        switch result {
        case .failure(let e):
            if debounced("unreachable", failing: true) || wasActive(.unreachable) {
                // The error text stays out of the message: it changes between checks (timeout, refused…)
                // and a changed message would raise the alarm again.
                _ = e
                current.append(HealthProblem(kind: .unreachable, severity: .alarm, message: "\(name) isn't answering"))
            }
            // Keep everything else as it was: we learned nothing about it.
            current += before.filter { $0.kind != .unreachable }
        case .success(let h):
            _ = debounced("unreachable", failing: false)
            if debounced("signal", failing: h.inputSignal == false) {
                current.append(HealthProblem(kind: .noSignal, severity: .alarm, message: "\(name): no input signal"))
            }
            var missing: [Int: Set<Int>] = [:]
            for p in h.ports {
                if debounced("link\(p.port)", failing: p.link == false && p.expected > 0) {
                    current.append(HealthProblem(kind: .linkDown(port: p.port), severity: .alarm,
                                                 message: "\(name) output \(p.port + 1): no link (cable or first cabinet)"))
                }
                var gone = Set<Int>()
                for c in p.cards {
                    if debounced("card\(p.port).\(c.index)", failing: !c.answered) { gone.insert(c.index) }
                    if let t = c.temperature {
                        let hotKind = HealthProblem.Kind.hot(port: p.port, index: c.index)
                        let limit = wasActive(hotKind) ? thresholds.maxTemperature - 2 : thresholds.maxTemperature
                        if t >= limit {
                            current.append(HealthProblem(kind: hotKind, severity: .warning,
                                                         message: "\(name) output \(p.port + 1) cabinet \(c.index + 1)\(Self.place(layout, p.port, c.index)): \(Self.fmt(t)) °C"))
                        }
                    }
                    if let v = c.voltage, v > 0.5 {
                        let k = HealthProblem.Kind.lowVoltage(port: p.port, index: c.index)
                        let limit = wasActive(k) ? thresholds.minVoltage + 0.1 : thresholds.minVoltage
                        if v < limit {
                            current.append(HealthProblem(kind: k, severity: .warning,
                                                         message: "\(name) output \(p.port + 1) cabinet \(c.index + 1)\(Self.place(layout, p.port, c.index)): \(Self.fmt(v)) V"))
                        }
                    }
                }
                // A dead link already explains its cabinets; don't list them twice.
                let linkDown = current.contains { $0.kind == .linkDown(port: p.port) }
                if !gone.isEmpty && !linkDown {
                    missing[p.port] = gone
                    current.append(HealthProblem(kind: .cabinetsMissing(port: p.port), severity: .alarm,
                                                 message: "\(name) output \(p.port + 1): \(Self.describe(gone, of: p.expected, layout: layout, port: p.port))"))
                } else if linkDown {
                    missing[p.port] = Set(0..<p.expected)
                }
            }
            missingCards[id] = missing
        }
        misses[id] = m
        problems[id] = current

        // Events: new problems, cleared ones, and a missing-cabinet list that changed (more dropped out,
        // or some came back). A temperature creeping from 85 to 86 °C is not a new event.
        var events: [HealthEvent] = []
        for p in current {
            if let old = before.first(where: { $0.kind == p.kind }) {
                if case .cabinetsMissing = p.kind, old.message != p.message {
                    events.append(HealthEvent(time: now, processor: name, severity: p.severity, message: p.message))
                }
            } else {
                events.append(HealthEvent(time: now, processor: name, severity: p.severity, message: p.message))
            }
        }
        for old in before where !current.contains(where: { $0.kind == old.kind }) {
            events.append(HealthEvent(time: now, processor: name, severity: .ok, message: Self.cleared(old, name: name)))
        }
        return events
    }

    static func fmt(_ v: Double) -> String { String(format: "%.1f", v) }

    static func place(_ layout: ScreenLayout?, _ port: Int, _ index: Int) -> String {
        guard let l = layout else { return "" }
        let c = l.chain(port)
        guard c.indices.contains(index) else { return "" }
        return " (column \(c[index].col + 1), row \(c[index].row + 1))"
    }

    /// "cabinets 4–8 of 8 not answering (from column 2, row 1)" style text.
    static func describe(_ gone: Set<Int>, of expected: Int, layout: ScreenLayout?, port: Int) -> String {
        let s = gone.sorted()
        // Contiguous tail = probably a cable break after the last good cabinet.
        if let first = s.first, s.last == expected - 1, s.count == expected - first {
            if first == 0 { return "all \(expected) cabinets not answering" }
            return "cabinets \(first + 1)–\(expected) of \(expected) not answering, check the cable after cabinet \(first)\(place(layout, port, first - 1))"
        }
        if s.count == 1 { return "cabinet \(s[0] + 1) of \(expected) not answering\(place(layout, port, s[0]))" }
        return "\(s.count) of \(expected) cabinets not answering: " + s.prefix(8).map { String($0 + 1) }.joined(separator: ", ") + (s.count > 8 ? " …" : "")
    }

    static func cleared(_ p: HealthProblem, name: String) -> String {
        switch p.kind {
        case .unreachable: return "\(name) is answering again"
        case .noSignal: return "\(name): input signal is back"
        case .linkDown(let port): return "\(name) output \(port + 1): link is back"
        case .cabinetsMissing(let port): return "\(name) output \(port + 1): all cabinets answering again"
        case .hot(let port, let i): return "\(name) output \(port + 1) cabinet \(i + 1): temperature back to normal"
        case .lowVoltage(let port, let i): return "\(name) output \(port + 1) cabinet \(i + 1): voltage back to normal"
        }
    }
}
