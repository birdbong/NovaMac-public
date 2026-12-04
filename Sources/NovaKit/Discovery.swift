import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A device that answered the LAN discovery broadcast.
public struct DiscoveredDevice: Hashable, Sendable {
    public var ip: String
    public var port: UInt16
    /// The full ASCII reply after "rpProMI:".
    public var info: String
    public var endpoint: String { "\(ip):\(port)" }
}

/// LAN discovery, as NovaLCT's WanLanDeviceFinder does it:
/// send ASCII "rqProMI:" to UDP 3800, collect "rpProMI:..." replies for about 2 seconds.
/// A plain reply means the device takes TCP on 5200. A reply containing "H_SUB_CARD"
/// lists 4-character sub-ports, each reached at ip:<that number>.
public enum LANDiscovery {
    public static let port: UInt16 = 3800
    public static let request = "rqProMI:"
    public static let replyPrefix = "rpProMI:"

    /// Turns one reply into device entries. Mirrors WanLanDeviceFinder.peer_ReceiveData.
    public static func parse(reply: String, from ip: String) -> [DiscoveredDevice] {
        guard reply.hasPrefix(replyPrefix) else { return [] }
        let body = String(reply.dropFirst(replyPrefix.count))
        if reply.contains("H_SUB_CARD") {
            let parts = body.replacingOccurrences(of: "H_SUB_CARD@^^@", with: "_").split(separator: "_")
            return parts.filter { $0.count == 4 }.compactMap { p in
                guard let n = UInt16(p) else { return nil }
                return DiscoveredDevice(ip: ip, port: n, info: body)
            }
        }
        return [DiscoveredDevice(ip: ip, port: TCPTransport.defaultPort, info: body)]
    }

    /// Broadcasts the request (or sends it to one IP) and waits for replies.
    /// - Parameters:
    ///   - targetIP: nil = broadcast on every interface; otherwise unicast to this address.
    ///   - listenOn3800: bind the local socket to 3800 like NovaLCT does, in case devices
    ///     reply to that port instead of to our source port. Falls back to a random port.
    public static func discover(targetIP: String? = nil, wait: TimeInterval = 2.0,
                                listenOn3800: Bool = true, destinationPort: UInt16 = port) throws -> [DiscoveredDevice] {
        #if canImport(Darwin)
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let s = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard s >= 0 else { throw posixError("socket") }
        defer { _ = systemClose(s) }
        var one: Int32 = 1
        let sz = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, sz)

        // No SO_REUSEADDR/REUSEPORT on purpose: if something else already owns 3800 (for
        // example novasim on this Mac), sharing the port would make us receive our own
        // request instead of the other side. In that case fall back to a random port.
        if !(listenOn3800 && bind(s, port: port)) {
            _ = bind(s, port: 0)
        }

        let payload = Array(request.utf8)
        let targets: [String] = targetIP.map { [$0] } ?? (["255.255.255.255"] + interfaceBroadcasts())
        for t in Set(targets) {
            guard let a = resolveIPv4(t) else { continue }
            _ = sendTo(s, payload, a, destinationPort)
        }

        var found: [DiscoveredDevice] = []
        let deadline = Date().addingTimeInterval(wait)
        var buf = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            var p = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            let ms = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            guard poll(&p, 1, ms) > 0 else { continue }
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(s, raw.baseAddress, raw.count, 0, $0, &fromLen)
                    }
                }
            }
            guard n > 0 else { continue }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            let ip = ipString(from.sin_addr)
            for d in parse(reply: text, from: ip) where !found.contains(d) { found.append(d) }
        }
        return found
    }

    static func bind(_ s: Int32, port: UInt16) -> Bool {
        var sin = sockaddr_in()
        #if canImport(Darwin)
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr = in_addr(s_addr: INADDR_ANY)
        let r = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Glibc.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        return r == 0
    }

    @discardableResult
    static func sendTo(_ s: Int32, _ bytes: [UInt8], _ addr: in_addr, _ port: UInt16) -> Int {
        var sin = sockaddr_in()
        #if canImport(Darwin)
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr = addr
        return bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &sin) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(s, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func ipString(_ a: in_addr) -> String {
        var a = a
        var out = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &out, socklen_t(INET_ADDRSTRLEN))
        return String(cString: out)
    }

    /// Directed broadcast address of every up IPv4 interface, skipping loopback and
    /// link-local (NovaLCT also skips 127.0.0.1 and 169.254.x.x).
    public static func interfaceBroadcasts() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var cur = list
        while let ifa = cur {
            defer { cur = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  let nm = ifa.pointee.ifa_netmask else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ip = ipString(in_addr(s_addr: addr))
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254") { continue }
            result.append(ipString(in_addr(s_addr: addr | ~mask)))
        }
        return result
    }
}
