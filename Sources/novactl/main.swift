// novactl: command-line client for Novastar senders.
//
//   novactl discover [--ip 192.168.0.10] [--wait 2]
//   novactl ports
//   novactl identify  (--host IP[:PORT] | --serial /dev/cu.xxx | --demo mctrl4k|vx1000)
//   novactl get-brightness  <connection> [--sender 0] [--port 0]
//   novactl set-brightness <0-100>% | <0-255> <connection> [--sender 0] [--ports 0-9]
//   novactl read <hex-address> <length> <connection> [--card] [--sender 0] [--port 0] [--card-index 0]
//   novactl map new|show|send|read ...   (screen mapping, see usage)
//   novactl save | pattern | show ...      (save to flash, test patterns, show files)
//   novactl health CONNECTION [--watch SECONDS]  (live health monitor)
//
// Add -v to print every packet.

import Foundation
import NovaKit

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
let verbose = args.contains("-v")
args.removeAll { $0 == "-v" }

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

func usage() -> Never {
    print("""
    usage:
      novactl discover [--ip ADDRESS] [--wait SECONDS]
      novactl ports
      novactl identify        CONNECTION
      novactl get-brightness  CONNECTION [--sender N] [--port N]
      novactl set-brightness  VALUE CONNECTION [--sender N] [--ports 0-9|0,2,5]
      novactl read ADDRESS LENGTH CONNECTION [--card] [--sender N] [--port N] [--card-index N]
      novactl map new FILE --cabinet WxH --grid COLSxROWS [--origin X,Y] [--per-port N]
                     [--start top-left|top-right|bottom-left|bottom-right] [--rows-first] [--no-snake] [--ports N]
      novactl map show FILE [--model mctrl4k|vx1000]
      novactl map send FILE CONNECTION [--sender N] --yes
      novactl map read CONNECTION [--sender N] [--cabinet WxH] [--out FILE]
      novactl save CONNECTION [--sender N] [--cabinet WxH] [--check-port N] [--sender-only|--cards-only] --yes
      novactl pattern NAME CONNECTION [--sender N] [--ports 0-9] [--card N]
          NAME: normal black freeze red green blue white hlines vlines diagonal gray aging
      novactl show new FILE --proc "NAME=CONN@LAYOUT.json[#MODEL]" ...   CONN: host:IP[:PORT] serial:PATH demo:MODEL
      novactl show info FILE
      novactl show send FILE [--save] --yes
      novactl show read FILE [--out FILE]
      novactl health CONNECTION [--sender N] [--watch SECONDS] [--count N] [--max-temp C] [--layout FILE]
    CONNECTION is one of --host IP[:PORT], --serial PATH, --demo mctrl4k|vx1000
    VALUE is 0-255, or a percentage like 50%
    add -v to print every packet
    """)
    exit(2)
}

func makeClient() -> NovaClient {
    let transport: ByteTransport
    if let h = option("--host") {
        let parts = h.split(separator: ":")
        let port = parts.count > 1 ? UInt16(parts[1]) ?? 5200 : 5200
        transport = TCPTransport(host: String(parts[0]), port: port)
    } else if let s = option("--serial") {
        transport = SerialTransport(path: s)
    } else if let d = option("--demo") {
        transport = LoopbackTransport(device: d.lowercased() == "vx1000" ? .vx1000() : .mctrl4k())
    } else {
        fail("need --host, --serial or --demo")
    }
    let c = NovaClient(transport: transport)
    if verbose { c.onLog = { e in print("\(e.direction.rawValue) \(e.text)") } }
    do { try c.open() } catch { fail("\(error)") }
    return c
}

func parsePorts(_ s: String) -> [UInt8] {
    if s.contains("-") {
        let p = s.split(separator: "-").compactMap { UInt8($0) }
        guard p.count == 2, p[0] <= p[1] else { fail("bad --ports \(s)") }
        return Array(p[0]...p[1])
    }
    return s.split(separator: ",").compactMap { UInt8($0) }
}

guard let cmd = args.first else { usage() }
let sender = UInt8(option("--sender") ?? "0") ?? 0

switch cmd {
case "discover":
    let wait = Double(option("--wait") ?? "2") ?? 2
    do {
        let found = try LANDiscovery.discover(targetIP: option("--ip"), wait: wait)
        if found.isEmpty { print("No devices answered.") }
        for d in found { print("\(d.endpoint)\t\(d.info)") }
    } catch { fail("\(error)") }

case "ports":
    let p = SerialTransport.availablePorts()
    print(p.isEmpty ? "No serial ports found." : p.joined(separator: "\n"))

case "identify":
    let c = makeClient()
    do {
        try c.arrangeAddresses()
        let all = c.identifyAll()
        if all.isEmpty { fail("No sender answered.") }
        for d in all {
            print("sender \(d.senderIndex): \(d.model.name) (model 0x\(String(d.model.id, radix: 16)))")
            print("  name: \(d.name.isEmpty ? "-" : d.name)")
            print("  serial: \(d.serialNumber.isEmpty ? "-" : d.serialNumber)")
            print("  outputs: \(d.model.ports.map(String.init) ?? "unknown")   max packet: \(d.maxPacketSize) bytes")
        }
    } catch { fail("\(error)") }

case "get-brightness":
    let c = makeClient()
    let port = UInt8(option("--port") ?? "0") ?? 0
    do {
        let v = try c.readBrightness(sender: sender, port: port)
        print("port \(port): \(v)/255 (\(Int((Double(v) / 255 * 100).rounded()))%)")
    } catch { fail("\(error)") }

case "set-brightness":
    guard args.count >= 2 else { usage() }
    let raw = args[1]
    let value: UInt8
    if raw.hasSuffix("%"), let pct = Double(raw.dropLast()), (0...100).contains(pct) {
        value = UInt8((pct / 100 * 255).rounded())
    } else if let v = UInt8(raw) {
        value = v
    } else { fail("brightness must be 0-255 or 0-100%") }
    let c = makeClient()
    let ports: [UInt8]
    if let p = option("--ports") { ports = parsePorts(p) }
    else {
        guard let id = try? c.identify(senderIndex: sender), let n = id.model.ports else {
            fail("don't know this model's port count; pass --ports, e.g. --ports 0-15")
        }
        ports = (0..<n).map(UInt8.init)
    }
    let results = c.setBrightness(value, sender: sender, ports: ports)
    for r in results { print("port \(r.port): \(r.error.map { "\($0)" } ?? "ok")") }
    print("set \(value)/255 on \(results.filter { $0.error == nil }.count)/\(results.count) ports (not saved to flash)")
    if results.contains(where: { $0.error != nil }) { exit(1) }

case "read":
    guard args.count >= 3, let addr = UInt32(args[1].replacingOccurrences(of: "0x", with: ""), radix: 16),
          let len = UInt16(args[2]) else { usage() }
    let c = makeClient()
    let card = args.contains("--card")
    do {
        let b = try c.readRegister(addr, length: len, sender: sender,
                                   deviceType: card ? .receivingCard : .sender,
                                   port: UInt8(option("--port") ?? "0") ?? 0,
                                   card: UInt16(option("--card-index") ?? "0") ?? 0)
        print(b.hex)
    } catch { fail("\(error)") }

case "map":
    runMap()

case "save":
    let c = makeClient()
    do {
        try c.arrangeAddresses()
        let id = try c.identify(senderIndex: sender)
        let (cw, ch) = pair(option("--cabinet"), "x", "--cabinet") ?? (128, 128)
        let ports: [UInt8] = option("--ports").map(parsePorts) ?? (0..<(id.model.ports ?? 16)).map(UInt8.init)
        let check = option("--check-port").flatMap { UInt8($0) } ?? ports.first
        guard args.contains("--yes") else {
            fail("this saves the current settings of \(id.model.name) sender \(sender) to flash, replacing what's saved now. Add --yes.")
        }
        let r = try c.saveToFlash(sender: sender, saveSender: !args.contains("--cards-only"),
                                  storeCards: !args.contains("--sender-only"), cabinetPixels: cw * ch,
                                  checkPort: check, ports: ports) { print("  \($0)") }
        print("sender saved: \(r.senderSaved)  cards saved: \(r.cardsStored)  cards confirmed: \(r.cardsConfirmed)")
        for n in r.notes { print("note: \(n)") }
    } catch { fail("\(error)") }

case "pattern":
    guard args.count >= 2 else { usage() }
    let name = args[1].lowercased()
    let c = makeClient()
    do {
        let id = try c.identify(senderIndex: sender)
        let ports: [UInt8] = option("--ports").map(parsePorts) ?? (0..<(id.model.ports ?? 16)).map(UInt8.init)
        let card = option("--card").flatMap { UInt16($0) } ?? TGAddress.broadcastCard
        let patterns: [String: TestPattern] = ["red": .red, "green": .green, "blue": .blue, "white": .white,
                                               "hlines": .horizontalLines, "vlines": .verticalLines,
                                               "diagonal": .diagonalLines, "gray": .grayRamp, "aging": .aging]
        let results: [NovaClient.PortResult]
        switch name {
        case "normal": results = c.eachPort(ports) { try c.setNormal(sender: sender, port: $0, card: card) }
        case "black": results = c.eachPort(ports) { try c.setBlackout(true, sender: sender, port: $0, card: card) }
        case "freeze": results = c.eachPort(ports) { try c.setFreeze(true, sender: sender, port: $0, card: card) }
        default:
            guard let p = patterns[name] else { fail("unknown pattern \(name)") }
            results = c.eachPort(ports) { try c.setTestPattern(p, sender: sender, port: $0, card: card) }
        }
        for r in results where r.error != nil { print("output \(Int(r.port) + 1): \(r.error!)") }
        print("\(name) on \(results.filter { $0.error == nil }.count)/\(results.count) outputs" + (card == TGAddress.broadcastCard ? "" : ", card \(card)") + " (live only)")
    } catch { fail("\(error)") }

case "show":
    runShow()

case "health":
    runHealth()

default:
    usage()
}

// MARK: - map

func pair(_ s: String?, _ sep: Character, _ what: String) -> (Int, Int)? {
    guard let s else { return nil }
    let p = s.lowercased().split(separator: sep).compactMap { Int($0) }
    guard p.count == 2 else { fail("bad \(what) \(s)") }
    return (p[0], p[1])
}

func loadLayout(_ path: String) -> ScreenLayout {
    do { return try JSONDecoder().decode(ScreenLayout.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
    catch { fail("can't read layout \(path): \(error)") }
}

func saveLayout(_ l: ScreenLayout, _ path: String) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
    do { try e.encode(l).write(to: URL(fileURLWithPath: path)) } catch { fail("can't write \(path): \(error)") }
}

/// Grid as text: each cell shows port number and chain position, e.g. "1.03".
func printGrid(_ l: ScreenLayout) {
    for r in 0..<l.rows {
        var line = ""
        for c in 0..<l.columns {
            if let o = l.owner(of: GridCell(col: c, row: r)) { line += String(format: " %2d.%02d", o.port + 1, o.index + 1) }
            else { line += "    . " }
        }
        print(line)
    }
}

func printPlan(_ l: ScreenLayout, model: NovaModel) {
    let plan = MappingPlan(layout: l)
    print("\(l.name): \(l.columns) x \(l.rows) cabinets of \(l.cabinetWidth) x \(l.cabinetHeight) px, wall at (\(l.originX), \(l.originY))")
    printGrid(l)
    let w = plan.inputWindow
    print("input window: x \(w.x) y \(w.y) w \(w.width) h \(w.height)")
    for p in plan.ports {
        let px = p.positions.count * l.cabinetWidth * l.cabinetHeight
        print("port \(p.port + 1): \(p.positions.count) cabinets, box x \(p.region.x) y \(p.region.y) w \(p.region.width) h \(p.region.height), \(px) px")
    }
    for i in l.validate(portCount: model.ports) { print(i) }
}

func runMap() {
    guard args.count >= 2 else { usage() }
    let sub = args[1]
    switch sub {
    case "new":
        guard args.count >= 3, let (cw, ch) = pair(option("--cabinet"), "x", "--cabinet"),
              let (cols, rows) = pair(option("--grid"), "x", "--grid") else { usage() }
        let (ox, oy) = pair(option("--origin"), ",", "--origin") ?? (0, 0)
        var l = ScreenLayout(name: URL(fileURLWithPath: args[2]).deletingPathExtension().lastPathComponent,
                             senderIndex: sender, cabinetWidth: cw, cabinetHeight: ch,
                             columns: cols, rows: rows, originX: ox, originY: oy)
        let start: StartCorner
        switch option("--start") ?? "top-left" {
        case "top-left": start = .topLeft
        case "top-right": start = .topRight
        case "bottom-left": start = .bottomLeft
        case "bottom-right": start = .bottomRight
        default: fail("bad --start")
        }
        let pattern = WiringPattern(start: start, vertical: !args.contains("--rows-first"), snake: !args.contains("--no-snake"))
        let perPort = Int(option("--per-port") ?? "") ?? (cols * rows)
        let left = l.autoDistribute(perPort: perPort, pattern: pattern, portCount: Int(option("--ports") ?? "16") ?? 16)
        saveLayout(l, args[2])
        printPlan(l, model: NovaModel(id: 0))
        if left > 0 { print("warning: \(left) cabinets not wired to any port (not enough ports)") }
        print("saved \(args[2])")

    case "show":
        guard args.count >= 3 else { usage() }
        let model = NovaModel(id: (option("--model") ?? "mctrl4k").lowercased() == "vx1000" ? 0x620C : 0x1103)
        let l = loadLayout(args[2])
        printPlan(l, model: model)
        let steps = MappingPlan(layout: l).steps(model: model, portCount: model.ports ?? 16)
        print("\(steps.count) steps for \(model.name):")
        for s in steps {
            switch s.kind {
            case let .write(dest, dt, port, card, a, d, r, _):
                let preview = d.count > 8 ? Array(d.prefix(8)).hex + " ... (\(d.count) bytes)" : d.hex
                print(String(format: "  0x%08X", a) + " dest \(dest) \(dt == .sender ? "sender" : "card") port \(port) card \(card)"
                      + (r != 0 ? " reserved \(r)" : "") + "  \(preview)   \(s.label)")
            case .pause(let t): print("  wait \(t) s   \(s.label)")
            }
        }

    case "send":
        guard args.count >= 3 else { usage() }
        var l = loadLayout(args[2])
        if option("--sender") != nil { l.senderIndex = sender }
        let c = makeClient()
        let id: DeviceIdentity
        do { try c.arrangeAddresses(); id = try c.identify(senderIndex: l.senderIndex) } catch { fail("\(error)") }
        printPlan(l, model: id.model)
        let issues = l.validate(portCount: id.model.ports)
        if issues.contains(where: { $0.level == .error }) { fail("not sending: fix the errors above") }
        guard args.contains("--yes") else {
            fail("this rewrites the screen mapping on \(id.model.name) sender \(l.senderIndex). Add --yes to send. (Live only, not saved to flash.)")
        }
        let steps = MappingPlan(layout: l).steps(model: id.model, portCount: id.model.ports ?? 16)
        do {
            try c.sendMapping(steps, partSize: id.maxPacketSize) { p in
                if p.done == p.total || p.done % 10 == 0 { print("  [\(p.done)/\(p.total)] \(p.label)") }
            }
            print("sent. Not saved to flash: power-cycling the processor restores its saved mapping.")
        } catch { fail("\(error)") }

    case "read":
        let c = makeClient()
        do {
            try c.arrangeAddresses()
            let id = try c.identify(senderIndex: sender)
            let back = try c.readMapping(sender: sender, portCount: id.model.ports ?? 16, partSize: id.maxPacketSize)
            let w = back.inputWindow
            print("\(id.model.name) sender \(sender): input window x \(w.x) y \(w.y) w \(w.width) (real \(back.realWidth)) h \(w.height)")
            for p in back.ports where p.cardCount > 0 {
                print("port \(p.port + 1): \(p.cardCount) cards, box x \(p.region.x) y \(p.region.y) w \(p.region.width) h \(p.region.height)")
                print("  " + p.positions.map { "(\($0.x),\($0.y))" }.joined(separator: " "))
            }
            if let (cw, ch) = pair(option("--cabinet"), "x", "--cabinet") {
                guard let l = back.toLayout(cabinetWidth: cw, cabinetHeight: ch) else {
                    fail("positions don't line up with \(cw) x \(ch) cabinets")
                }
                printGrid(l)
                if let out = option("--out") { saveLayout(l, out); print("saved \(out)") }
            }
        } catch { fail("\(error)") }

    default:
        usage()
    }
}


// MARK: - show files

func loadShow(_ path: String) -> ShowFile {
    do { return try ShowFile.decode(Data(contentsOf: URL(fileURLWithPath: path))) }
    catch { fail("can't read show \(path): \(error)") }
}

func saveShow(_ s: ShowFile, _ path: String) {
    do { try s.encoded().write(to: URL(fileURLWithPath: path)) } catch { fail("can't write \(path): \(error)") }
}

/// Opens a client for one processor and identifies its sender.
func connect(_ p: RigProcessor) throws -> (NovaClient, DeviceIdentity) {
    let c = NovaClient(transport: p.connection.makeTransport())
    if verbose { c.onLog = { e in print("\(p.name) \(e.direction.rawValue) \(e.text)") } }
    try c.open()
    try c.arrangeAddresses()
    return (c, try c.identify(senderIndex: p.senderIndex))
}

func printShow(_ s: ShowFile) {
    print("show \"\(s.name)\": \(s.processors.count) processors")
    for p in s.processors {
        let n = p.layout.chains.reduce(0) { $0 + $1.cells.count }
        print("- \(p.name): \(p.model.name) via \(p.connection.summary), sender \(p.senderIndex), \(n) cabinets on \(p.wiredPorts.count) outputs"
              + (p.brightness.map { ", brightness \($0)/255" } ?? ""))
    }
}

func runShow() {
    guard args.count >= 3 else { usage() }
    let sub = args[1], path = args[2]
    switch sub {
    case "new":
        var procs: [RigProcessor] = []
        var i = 0
        while i < args.count {
            if args[i] == "--proc", i + 1 < args.count {
                // NAME=CONN@LAYOUT[#MODEL]
                let spec = args[i + 1]
                guard let eq = spec.firstIndex(of: "=") else { fail("bad --proc \(spec)") }
                let name = String(spec[..<eq])
                var rest = String(spec[spec.index(after: eq)...])
                var modelID: UInt16?
                if let h = rest.lastIndex(of: "#") {
                    modelID = rest[rest.index(after: h)...].lowercased() == "vx1000" ? 0x620C : 0x1103
                    rest = String(rest[..<h])
                }
                var layout = ScreenLayout(name: name)
                if let at = rest.lastIndex(of: "@") {
                    layout = loadLayout(String(rest[rest.index(after: at)...]))
                    rest = String(rest[..<at])
                }
                guard let conn = ConnectionSpec.parse(rest) else { fail("bad connection \(rest)") }
                var p = RigProcessor(name: name, connection: conn, senderIndex: layout.senderIndex,
                                     modelID: modelID ?? (conn.kind == .demo ? conn.demoModelID : 0x1103), layout: layout)
                let pos = ShowFile(processors: procs).nextStagePosition()
                p.stageX = pos.x; p.stageY = pos.y
                procs.append(p)
                i += 2
            } else { i += 1 }
        }
        let show = ShowFile(name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, processors: procs)
        saveShow(show, path)
        printShow(show)
        print("saved \(path)")

    case "info":
        printShow(loadShow(path))

    case "send":
        let show = loadShow(path)
        printShow(show)
        guard args.contains("--yes") else {
            fail("this replaces the mapping" + (args.contains("--save") ? " and saved settings" : "") + " on every processor above. Add --yes.")
        }
        var failed = false
        for p in show.processors {
            do {
                let (c, id) = try connect(p)
                defer { c.close() }
                let check = p.check(id)
                if !check.ok { check.problems.forEach { print("STOP: \($0)") }; failed = true; continue }
                let r = try c.sendShowProcessor(p, identity: id, save: args.contains("--save")) { print("  \($0)") }
                var line = "\(p.name): mapping sent"
                if p.brightness != nil { line += ", brightness on \(r.brightnessPorts) outputs" }
                if let s = r.save { line += ", saved (sender \(s.senderSaved), cards \(s.cardsStored), confirmed \(s.cardsConfirmed))" }
                print(line)
                r.brightnessFailures.forEach { print("  output \(Int($0.port) + 1): \($0.error!)") }
                r.save?.notes.forEach { print("  note: \($0)") }
            } catch {
                print("\(p.name): \(error)"); failed = true
            }
        }
        if failed { exit(1) }

    case "read":
        var show = loadShow(path)
        for (i, p) in show.processors.enumerated() {
            do {
                let (c, id) = try connect(p)
                defer { c.close() }
                show.processors[i].expectedSerial = id.serialNumber
                show.processors[i].modelID = id.model.id
                let r = try c.readShowProcessor(p, identity: id)
                if let l = r.layout { show.processors[i].layout = l }
                else { print("\(p.name): positions don't fit a grid; kept the file's layout") }
                if let b = r.brightness { show.processors[i].brightness = b }
                let n = r.readback.ports.reduce(0) { $0 + $1.cardCount }
                print("\(p.name): \(id.model.name) SN \(id.serialNumber), \(n) cards, brightness \(r.brightness.map(String.init) ?? "?")")
            } catch {
                print("\(p.name): \(error)")
            }
        }
        let out = option("--out") ?? path
        saveShow(show, out)
        print("saved \(out)")

    default:
        usage()
    }
}


// MARK: - health

func printHealth(_ h: ProcessorHealth) {
    let sig = h.inputSignal.map { $0 ? "yes" : "NO" } ?? "?"
    let hz = h.refreshHz.map { String(format: "%.1f Hz", $0) } ?? "?"
    print("input signal: \(sig)  refresh: \(hz)  cabinets answering: \(h.answeringCards)/\(h.expectedCards)")
    for p in h.ports {
        let link = p.link.map { $0 ? "link" : "NO LINK" } ?? "link ?"
        let t = p.maxTemperature.map { String(format: "max %.1f C", $0) } ?? "no temp"
        let v = p.minVoltage.map { String(format: "min %.1f V", $0) } ?? "no volt"
        print(String(format: "  output %2d  %-7@  %3d/%-3d  %@  %@", p.port + 1, link as NSString, p.answering, p.expected, t as NSString, v as NSString))
    }
}

func runHealth() {
    let c = makeClient()
    do {
        try c.arrangeAddresses()
        let id = try c.identify(senderIndex: sender)
        let portCount = min(id.model.ports ?? 16, 16)
        var layout: ScreenLayout?
        var expected: [Int: Int]
        if let f = option("--layout") {
            let l = loadLayout(f)
            layout = l
            expected = Dictionary(uniqueKeysWithValues: l.chains.filter { !$0.cells.isEmpty }.map { ($0.port, $0.cells.count) })
        } else {
            expected = try c.readCardCounts(sender: sender, portCount: portCount)
        }
        print("\(id.model.name) sender \(sender): watching \(expected.values.reduce(0, +)) cabinets on \(expected.count) outputs")
        guard let every = option("--watch").flatMap(Double.init) else {
            printHealth(try c.readHealth(sender: sender, expected: expected, portCount: portCount, partSize: id.maxPacketSize))
            return
        }
        var th = HealthThresholds()
        if let t = option("--max-temp").flatMap(Double.init) { th.maxTemperature = t }
        let tracker = HealthTracker(thresholds: th)
        let pid = UUID()
        let limit = option("--count").flatMap(Int.init) ?? Int.max
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        var n = 0
        while n < limit {
            n += 1
            let r = Result { () -> ProcessorHealth in
                if !c.isOpen { try c.open(); try c.arrangeAddresses() }   // reopen a dropped link
                return try c.readHealth(sender: sender, expected: expected, portCount: portCount, partSize: id.maxPacketSize)
            }
            let events = tracker.ingest(id: pid, name: id.model.name, layout: layout, result: r)
            let stamp = f.string(from: Date())
            switch r {
            case .success(let h):
                let hot = h.ports.compactMap(\.maxTemperature).max().map { String(format: ", max %.1f C", $0) } ?? ""
                print("\(stamp) \(h.answeringCards)/\(h.expectedCards) cabinets, signal \(h.inputSignal.map { $0 ? "yes" : "NO" } ?? "?")\(hot), \(tracker.problems[pid]?.count ?? 0) problems")
            case .failure(let e):
                print("\(stamp) no answer: \(e)")
            }
            for e in events {
                let tag = e.severity == .alarm ? "ALARM" : (e.severity == .warning ? "WARN " : "OK   ")
                print("\(stamp) \(tag) \(e.message)")
            }
            if n < limit { Thread.sleep(forTimeInterval: every) }
        }
    } catch { fail("\(error)") }
}
