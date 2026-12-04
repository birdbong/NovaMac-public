// novasim: a fake Novastar sender for testing without hardware.
//
//   novasim [--model mctrl4k|vx1000] [--name NAME] [--tcp-port 5200] [--udp-port 3800] [--pty] [--no-udp]
//
// kill -USR1 <pid> simulates a power cycle (only saved settings survive).
// kill -USR2 <pid> steps through faults: cable break, link down, hot cabinet, no signal, none.
//
// It answers LAN discovery on UDP, takes TG packets on TCP, and with --pty also opens a
// pseudo serial port you can point the app at as if it were the USB connection.

import Foundation
import NovaKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

setvbuf(stdout, nil, _IOLBF, 0)

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }

if flag("--help") || flag("-h") {
    print("usage: novasim [--model mctrl4k|vx1000] [--name NAME] [--tcp-port 5200] [--udp-port 3800] [--pty] [--no-udp]")
    exit(0)
}

let device: SimulatedDevice = (option("--model")?.lowercased() == "vx1000") ? .vx1000() : .mctrl4k()
if let n = option("--name") { device.name = n }
let tcpPort = UInt16(option("--tcp-port") ?? "5200") ?? 5200
let udpPort = UInt16(option("--udp-port") ?? "3800") ?? 3800

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)")
}

func describe(_ r: TGRequest) -> String {
    let op = r.opcode == .read ? "read \(r.readLength)B" : "write \(r.data.hex)"
    let target = r.deviceType == .sender ? "sender" : "card \(r.card) on port \(r.port)"
    return "\(op) @" + String(format: "0x%08X", r.address) + " -> sender \(r.destination), \(target)"
}

/// One word per output: video, black, freeze or the test pattern name.
func screenSummary() -> String {
    (0..<device.ports).map { p -> String in
        let port = UInt8(p)
        if device.control(ControlRegister.blackout, port: port) == 255 { return "\(p + 1):black" }
        if device.control(ControlRegister.freeze, port: port) == 255 { return "\(p + 1):freeze" }
        if let t = device.control(ControlRegister.testPattern, port: port), let pat = TestPattern(rawValue: t), pat != .normal {
            return "\(p + 1):\(pat)"
        }
        return "\(p + 1):video"
    }.joined(separator: " ")
}

/// Serves one byte stream (TCP client or pty) until it closes.
func serve(fd: Int32, label: String, quietClose: Bool = false) {
    var parser = TGStreamParser(kind: .requests)
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, 4096) }
        if n < 0 && (errno == EAGAIN || errno == EINTR) {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0); _ = poll(&p, 1, 500); continue
        }
        if n <= 0 { if !quietClose { log("\(label): closed") }; return }
        let before = device.history.count
        let out = device.process(&parser, incoming: Array(buf[0..<n]))
        for r in device.history[before...] { log("\(label): \(describe(r))") }
        if !out.isEmpty {
            _ = out.withUnsafeBytes { write(fd, $0.baseAddress!, out.count) }
        }
        let b = device.brightness.sorted { $0.key < $1.key }.map { "\($0.value)" }.joined(separator: " ")
        let new = device.history[before...]
        if new.contains(where: { $0.address == TGRegister.globalBrightness && $0.opcode == .write }) {
            log("brightness per port now: \(b)")
        }
        if new.contains(where: { $0.opcode == .write && $0.address == ControlRegister.saveSender && $0.deviceType == .sender }) {
            log("SAVED sender settings to flash (\(device.senderSaveCount) so far)")
        }
        if new.contains(where: { $0.opcode == .write && $0.address == ControlRegister.storeCardsToFlash && $0.deviceType == .receivingCard }) {
            log("SAVED receiving cards to flash (\(device.cardStoreCount) so far)")
        }
        if new.contains(where: { $0.opcode == .write && $0.deviceType == .receivingCard
                                 && [ControlRegister.blackout, ControlRegister.testPattern, ControlRegister.freeze].contains($0.address) }) {
            log("screen now: " + screenSummary())
        }
    }
}

// MARK: TCP

#if canImport(Darwin)
let tcp = socket(AF_INET, SOCK_STREAM, 0)
#else
let tcp = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
#endif
var one: Int32 = 1
setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
var sin = sockaddr_in()
#if canImport(Darwin)
sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
#endif
sin.sin_family = sa_family_t(AF_INET)
sin.sin_port = tcpPort.bigEndian
sin.sin_addr = in_addr(s_addr: INADDR_ANY)
let bound = withUnsafePointer(to: &sin) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(tcp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
}
guard bound == 0, listen(tcp, 4) == 0 else {
    print("novasim: can't listen on TCP \(tcpPort): \(String(cString: strerror(errno)))"); exit(1)
}
log("\(device.model.name) \"\(device.name)\" listening on TCP \(tcpPort)")
Thread.detachNewThread {
    while true {
        let c = accept(tcp, nil, nil)
        if c < 0 { continue }
        #if canImport(Darwin)
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        log("TCP client connected")
        Thread.detachNewThread { serve(fd: c, label: "tcp"); close(c) }
    }
}

// MARK: UDP discovery

if !flag("--no-udp") {
    #if canImport(Darwin)
    let udp = socket(AF_INET, SOCK_DGRAM, 0)
    #else
    let udp = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
    #endif
    setsockopt(udp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(udp, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(udp, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
    var u = sin; u.sin_port = udpPort.bigEndian
    let ok = withUnsafePointer(to: &u) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if ok != 0 {
        log("can't bind UDP \(udpPort) (\(String(cString: strerror(errno)))); discovery disabled")
    } else {
        log("answering discovery on UDP \(udpPort)")
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                var from = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { raw in
                    withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, raw.baseAddress, raw.count, 0, $0, &len) }
                    }
                }
                guard n > 0 else { continue }
                let text = String(decoding: buf[0..<n], as: UTF8.self)
                guard text.hasPrefix(LANDiscovery.request) else { continue }
                let reply = Array((LANDiscovery.replyPrefix + device.discoveryInfo).utf8)
                _ = reply.withUnsafeBytes { raw in
                    withUnsafePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, raw.baseAddress, raw.count, 0, $0, len) }
                    }
                }
                var a = from.sin_addr
                var ipb = [CChar](repeating: 0, count: 16); inet_ntop(AF_INET, &a, &ipb, 16)
                log("discovery request from \(String(cString: ipb)):\(UInt16(bigEndian: from.sin_port)), replied")
            }
        }
    }
}

// MARK: Pseudo serial port

if flag("--pty") {
    #if canImport(Darwin)
    let m = posix_openpt(O_RDWR | O_NOCTTY)
    guard m >= 0, grantpt(m) == 0, unlockpt(m) == 0, let name = ptsname(m) else {
        print("novasim: can't create a pty"); exit(1)
    }
    let path = String(cString: name)
    #else
    // glibc hides posix_openpt from Swift; do the same thing by hand.
    let m = open("/dev/ptmx", O_RDWR | O_NOCTTY)
    var unlock: Int32 = 0
    var ptn: UInt32 = 0
    guard m >= 0, ioctl(m, UInt(0x4004_5431) /* TIOCSPTLCK */, &unlock) == 0, ioctl(m, UInt(0x8004_5430) /* TIOCGPTN */, &ptn) == 0 else {
        print("novasim: can't create a pty"); exit(1)
    }
    let path = "/dev/pts/\(ptn)"
    #endif
    var t = termios(); tcgetattr(m, &t); cfmakeraw(&t); tcsetattr(m, TCSANOW, &t)
    log("serial (pty) ready at \(path)  <- use this as the serial port")
    Thread.detachNewThread {
        // With nothing on the other end, reads fail at once; wait quietly and retry.
        while true { serve(fd: m, label: "serial", quietClose: true); Thread.sleep(forTimeInterval: 0.2) }
    }
}

// kill -USR1 <pid> acts like a power cycle: only saved settings come back.
// kill -USR2 <pid> steps through faults for the health monitor.
nonisolated(unsafe) var powerCycleRequested: sig_atomic_t = 0
nonisolated(unsafe) var nextFaultRequested: sig_atomic_t = 0
signal(SIGUSR1) { _ in powerCycleRequested = 1 }
signal(SIGUSR2) { _ in nextFaultRequested = 1 }

/// Fault presets, in the order kill -USR2 steps through them.
func faultPreset(_ n: Int) -> SimulatedDevice.Faults {
    var f = SimulatedDevice.Faults()
    switch n % 5 {
    case 1: f.breakPort = 0; f.breakAfter = 3
    case 2: f.linkDownPort = 1
    case 3: f.hotPort = 0; f.hotIndex = 0
    case 4: f.noSignal = true
    default: break
    }
    return f
}
var faultStep = 0

log("Ctrl-C to stop. kill -USR1 \(getpid()) simulates a power cycle; kill -USR2 \(getpid()) steps through faults.")
while true {
    sleep(1)
    if nextFaultRequested != 0 {
        nextFaultRequested = 0
        faultStep += 1
        let f = faultPreset(faultStep)
        device.setFaults(f)
        log("FAULT: \(f.summary)")
    }
    if powerCycleRequested != 0 {
        powerCycleRequested = 0
        device.powerCycle()
        log("POWER CYCLE: restored saved settings. Brightness per port: "
            + device.brightness.sorted { $0.key < $1.key }.map { "\($0.value)" }.joined(separator: " "))
    }
}
