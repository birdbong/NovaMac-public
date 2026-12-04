import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum NovaError: Error, CustomStringConvertible, Equatable {
    case transport(String)
    case timeout
    case nack(UInt8)
    case badReply(String)
    case notConnected
    case cancelled
    case stepFailed(String, String)

    public var description: String {
        switch self {
        case .transport(let s): return "Connection error: \(s)"
        case .timeout: return "No reply from the device (timed out)"
        case .nack(let c): return String(format: "Device rejected the command (ack code 0x%02X)", c)
        case .badReply(let s): return "Unexpected reply: \(s)"
        case .notConnected: return "Not connected"
        case .cancelled: return "Cancelled"
        case let .stepFailed(step, why): return "Failed at \"\(step)\": \(why)"
        }
    }
}

func posixError(_ what: String) -> NovaError {
    .transport("\(what): \(String(cString: strerror(errno)))")
}

/// A byte pipe to a device: serial port or TCP socket.
public protocol ByteTransport: AnyObject {
    var label: String { get }
    var isOpen: Bool { get }
    func open() throws
    func close()
    func write(_ bytes: [UInt8]) throws
    /// Waits up to `timeout` for bytes. Returns an empty array on timeout.
    func read(timeout: TimeInterval) throws -> [UInt8]
}

/// Shared file-descriptor plumbing for serial and TCP.
public class FDTransport {
    var fd: Int32 = -1
    public var isOpen: Bool { fd >= 0 }

    public func close() {
        if fd >= 0 { _ = systemClose(fd) }
        fd = -1
    }

    deinit { close() }

    public func write(_ bytes: [UInt8]) throws {
        guard fd >= 0 else { throw NovaError.notConnected }
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                writeSome(raw.baseAddress!.advanced(by: sent), bytes.count - sent)
            }
            if n < 0 {
                if errno == EAGAIN || errno == EINTR {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 1000)
                    continue
                }
                // The link is gone (reset, unplugged): close it, so isOpen tells callers to reopen.
                let e = posixError("write")
                close()
                throw e
            }
            sent += n
        }
    }

    func writeSome(_ ptr: UnsafeRawPointer, _ count: Int) -> Int {
        systemWrite(fd, ptr, count)
    }

    public func read(timeout: TimeInterval) throws -> [UInt8] {
        guard fd >= 0 else { throw NovaError.notConnected }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ms = Int32(max(0, min(timeout, 60)) * 1000)
        let r = poll(&p, 1, ms)
        if r < 0 { if errno == EINTR { return [] }; throw posixError("poll") }
        if r == 0 { return [] }
        if p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 && p.revents & Int16(POLLIN) == 0 {
            close()
            throw NovaError.transport("connection closed")
        }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBytes { systemRead(fd, $0.baseAddress!, 4096) }
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { return [] }
            let e = posixError("read")
            close()
            throw e
        }
        if n == 0 { close(); throw NovaError.transport("connection closed by device") }
        return Array(buf[0..<n])
    }
}

// Thin wrappers so the names don't clash with our own methods.
@inline(__always) func systemClose(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(fd)
    #else
    return Glibc.close(fd)
    #endif
}
@inline(__always) func systemRead(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.read(fd, p, n)
    #else
    return Glibc.read(fd, p, n)
    #endif
}
@inline(__always) func systemWrite(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(fd, p, n)
    #else
    return Glibc.write(fd, p, n)
    #endif
}

// MARK: - Serial

/// USB serial (CP210x / FTDI bridge) at 115200 8N1, as NovaLCT opens it.
public final class SerialTransport: FDTransport, ByteTransport {
    public let path: String
    public var label: String { path }

    public init(path: String) { self.path = path }

    public func open() throws {
        close()
        let f = path.withCString { systemOpen($0, O_RDWR | O_NOCTTY | O_NONBLOCK) }
        guard f >= 0 else { throw posixError("open \(path)") }
        var t = termios()
        guard tcgetattr(f, &t) == 0 else { _ = systemClose(f); throw posixError("tcgetattr") }
        cfmakeraw(&t)
        cfsetispeed(&t, speed_t(B115200))
        cfsetospeed(&t, speed_t(B115200))
        // 8 data bits, no parity, 1 stop bit, no flow control, ignore modem lines.
        // (Each constant converted on its own: their C types differ between macOS and Linux.)
        #if canImport(Darwin)
        let hwFlow = tcflag_t(CCTS_OFLOW) | tcflag_t(CRTS_IFLOW)   // CRTSCTS on macOS
        #else
        let hwFlow = tcflag_t(CRTSCTS)
        #endif
        t.c_cflag &= ~(tcflag_t(PARENB) | tcflag_t(CSTOPB) | tcflag_t(CSIZE) | hwFlow)
        t.c_cflag |= tcflag_t(CS8) | tcflag_t(CLOCAL) | tcflag_t(CREAD)
        t.c_iflag &= ~(tcflag_t(IXON) | tcflag_t(IXOFF) | tcflag_t(IXANY))
        guard tcsetattr(f, TCSANOW, &t) == 0 else { _ = systemClose(f); throw posixError("tcsetattr") }
        tcflush(f, TCIOFLUSH)
        fd = f
    }

    /// Serial ports a Novastar sender could be on. On macOS these are the /dev/cu.* call-out devices.
    public static func availablePorts() -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: "/dev") else { return [] }
        #if os(macOS)
        // USB serial bridges only (CP210x "SLAB", FTDI/Prolific "usbserial", CDC "usbmodem", CH34x "wch").
        // Bluetooth speakers and the like also appear as cu.* and are left out.
        let picked = names.filter { n in
            guard n.hasPrefix("cu.") else { return false }
            let l = n.lowercased()
            return l.contains("usb") || l.contains("slab") || l.contains("wch")
        }
        #else
        let picked = names.filter { $0.hasPrefix("ttyUSB") || $0.hasPrefix("ttyACM") }
        #endif
        return picked.sorted().map { "/dev/" + $0 }
    }
}

@inline(__always) func systemOpen(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.open(path, flags)
    #else
    return Glibc.open(path, flags)
    #endif
}

// MARK: - TCP

/// LAN control: raw TG packets over TCP, port 5200 by default.
public final class TCPTransport: FDTransport, ByteTransport {
    public static let defaultPort: UInt16 = 5200
    public let host: String
    public let port: UInt16
    public let connectTimeout: TimeInterval
    public var label: String { "\(host):\(port)" }

    public init(host: String, port: UInt16 = TCPTransport.defaultPort, connectTimeout: TimeInterval = 2) {
        self.host = host; self.port = port; self.connectTimeout = connectTimeout
    }

    public func open() throws {
        close()
        guard let addr = resolveIPv4(host) else { throw NovaError.transport("can't resolve \(host)") }
        #if canImport(Darwin)
        let s = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard s >= 0 else { throw posixError("socket") }
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var nodelay: Int32 = 1
        setsockopt(s, Int32(IPPROTO_TCP), TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)

        var sin = sockaddr_in()
        #if canImport(Darwin)
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr = addr
        let r = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r != 0 && errno != EINPROGRESS { let e = posixError("connect"); _ = systemClose(s); throw e }
        if r != 0 {
            var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&p, 1, Int32(connectTimeout * 1000))
            if pr <= 0 { _ = systemClose(s); throw NovaError.transport("connect to \(label) timed out") }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 {
                _ = systemClose(s)
                throw NovaError.transport("connect to \(label): \(String(cString: strerror(err)))")
            }
        }
        fd = s
    }

    override func writeSome(_ ptr: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return send(fd, ptr, count, 0)
        #else
        return send(fd, ptr, count, Int32(MSG_NOSIGNAL))
        #endif
    }
}

func resolveIPv4(_ host: String) -> in_addr? {
    var a = in_addr()
    if inet_pton(AF_INET, host, &a) == 1 { return a }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
    defer { freeaddrinfo(res) }
    guard let sa = first.pointee.ai_addr else { return nil }
    return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
}
