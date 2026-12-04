import Foundation
import os

// SPIKE (#2236) — not for merge. Listens on a PF_ROUTE socket and logs every
// message beside what the ARP table sysctl shows, so the two can be timed
// against each other.
public enum RoutingSocketProbe {
    private static let log = Logger(subsystem: "app.kernova", category: "RouteProbe")

    struct Neighbor: Equatable {
        var mac: String
        var expiry: Int
        var flags: Int32
    }

    struct NeighborKey: Hashable {
        var ip: UInt32
        var ifIndex: Int
    }

    /// Starts the socket listener and a 250 ms table poll, each on its own
    /// thread. `emit` receives every line; `nil` logs at notice.
    public static func start(emit: (@Sendable (String) -> Void)? = nil) {
        let out: @Sendable (String) -> Void =
            emit ?? { line in log.notice("\(line, privacy: .public)") }
        let say: @Sendable (String) -> Void = { out("[\(stamp())] \($0)") }

        let fd = socket(PF_ROUTE, SOCK_RAW, AF_INET)
        if fd < 0 {
            say("socket(PF_ROUTE, SOCK_RAW, AF_INET) FAILED errno=\(errno) \(String(cString: strerror(errno)))")
        } else {
            var size: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, &length)
            say("socket(PF_ROUTE, SOCK_RAW, AF_INET) OPEN fd=\(fd) rcvbuf=\(size) pid=\(getpid())")
            Thread.detachNewThread { listen(fd: fd, say: say) }
        }
        Thread.detachNewThread { poll(say: say) }
    }

    private static func stamp() -> String {
        String(format: "%.3f", Date().timeIntervalSince1970)
    }

    // MARK: Socket

    private static func listen(fd: Int32, say: @Sendable (String) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                let code = errno
                say("MSG read FAILED errno=\(code) \(String(cString: strerror(code)))")
                if code == EINTR || code == ENOBUFS { continue }
                return
            }
            if count == 0 {
                say("MSG read returned 0 — socket closed")
                return
            }
            buffer.withUnsafeBytes { raw in
                describe(UnsafeRawBufferPointer(rebasing: raw.prefix(count)), say: say)
            }
        }
    }

    private static let typeNames: [Int32: String] = [
        RTM_ADD: "RTM_ADD", RTM_DELETE: "RTM_DELETE", RTM_CHANGE: "RTM_CHANGE", RTM_GET: "RTM_GET",
        RTM_LOSING: "RTM_LOSING", RTM_REDIRECT: "RTM_REDIRECT", RTM_MISS: "RTM_MISS",
        RTM_LOCK: "RTM_LOCK", RTM_OLDADD: "RTM_OLDADD", RTM_OLDDEL: "RTM_OLDDEL",
        RTM_RESOLVE: "RTM_RESOLVE", RTM_NEWADDR: "RTM_NEWADDR", RTM_DELADDR: "RTM_DELADDR",
        RTM_IFINFO: "RTM_IFINFO", RTM_NEWMADDR: "RTM_NEWMADDR", RTM_DELMADDR: "RTM_DELMADDR",
        RTM_IFINFO2: "RTM_IFINFO2", RTM_NEWMADDR2: "RTM_NEWMADDR2", RTM_GET2: "RTM_GET2",
    ]

    private static let routeTypes: Set<Int32> = [
        RTM_ADD, RTM_DELETE, RTM_CHANGE, RTM_GET, RTM_LOSING, RTM_REDIRECT, RTM_MISS, RTM_LOCK,
        RTM_OLDADD, RTM_OLDDEL, RTM_RESOLVE,
    ]

    /// One `read` returns one message; a longer buffer is walked anyway.
    private static func describe(_ bytes: UnsafeRawBufferPointer, say: @Sendable (String) -> Void) {
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            let type = Int32(bytes[offset + 3])
            guard length >= 4, offset + length <= bytes.count else {
                say("MSG malformed len=\(length) at=\(offset) of=\(bytes.count)")
                return
            }
            let message = UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + length)])
            let name = typeNames[type] ?? "type\(type)"
            if routeTypes.contains(type), length >= MemoryLayout<rt_msghdr>.size {
                let header = message.loadUnaligned(as: rt_msghdr.self)
                let parsed = addresses(
                    UnsafeRawBufferPointer(rebasing: message[MemoryLayout<rt_msghdr>.size...]),
                    bits: header.rtm_addrs)
                let now = Int(Date().timeIntervalSince1970)
                let expire = Int(header.rtm_rmx.rmx_expire)
                say(
                    "MSG \(name) len=\(length) if=\(ifName(Int(header.rtm_index))) flags=\(flagNames(header.rtm_flags)) "
                        + "addrs=0x\(String(header.rtm_addrs, radix: 16)) pid=\(header.rtm_pid) errno=\(header.rtm_errno) "
                        + "expire=\(expire)(\(expire == 0 ? "none" : "\(expire - now)s")) "
                        + "dst=\(parsed.dst.map(ipString) ?? "-") gw=\(parsed.gateway ?? "-")")
                if let dst = parsed.dst, header.rtm_flags & RTF_LLINFO != 0 {
                    let table = (try? readTable()) ?? [:]
                    let matches = table.filter { $0.key.ip == dst }
                    if matches.isEmpty {
                        say("  TABLE@MSG \(ipString(dst)): no entry (table holds \(table.count))")
                    }
                    for (key, neighbor) in matches {
                        say("  TABLE@MSG \(line(key, neighbor, now: now))")
                    }
                }
            } else {
                // if_msghdr and ifa_msghdr both carry the interface index at
                // different offsets; the type and length are what matter here.
                say("MSG \(name) len=\(length)")
            }
            offset += length
        }
    }

    // MARK: Table

    private static func poll(say: @Sendable (String) -> Void) {
        var last: [NeighborKey: Neighbor]?
        var failing = false
        while true {
            do {
                let table = try readTable()
                failing = false
                let now = Int(Date().timeIntervalSince1970)
                if var known = last {
                    for (key, neighbor) in table {
                        if let old = known[key] {
                            // The reported expiry wobbles by a second between
                            // reads of an untouched entry; only a real move is
                            // a change, measured from the last one logged.
                            let moved = old.mac != neighbor.mac || old.flags != neighbor.flags
                                || abs(old.expiry - neighbor.expiry) > 3
                            if moved {
                                known[key] = neighbor
                                say(
                                    "POLL CHANGED \(line(key, neighbor, now: now)) (was mac=\(old.mac) expiry=\(old.expiry) flags=\(flagNames(old.flags)))"
                                )
                            }
                        } else {
                            known[key] = neighbor
                            say("POLL ADDED \(line(key, neighbor, now: now))")
                        }
                    }
                    for (key, neighbor) in known where table[key] == nil {
                        known[key] = nil
                        say("POLL REMOVED \(line(key, neighbor, now: now))")
                    }
                    last = known
                } else {
                    say("POLL START \(table.count) entries")
                    for (key, neighbor) in table { say("POLL INITIAL \(line(key, neighbor, now: now))") }
                    last = table
                }
            } catch {
                if !failing { say("POLL sysctl FAILED \(error)") }
                failing = true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private static func line(_ key: NeighborKey, _ neighbor: Neighbor, now: Int) -> String {
        let remaining = neighbor.expiry == 0 ? "permanent" : "\(neighbor.expiry - now)s"
        return
            "\(ipString(key.ip)) on \(ifName(key.ifIndex)) mac=\(neighbor.mac) expiry=\(neighbor.expiry)(\(remaining)) flags=\(flagNames(neighbor.flags))"
    }

    struct SysctlError: Error { let code: Int32 }

    private static func readTable() throws -> [NeighborKey: Neighbor] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { throw SysctlError(code: errno) }
        var length = size + 8192
        var buffer = [UInt8](repeating: 0, count: length)
        let status = buffer.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &length, nil, 0) }
        guard status == 0 else { throw SysctlError(code: errno) }
        var table: [NeighborKey: Neighbor] = [:]
        buffer.withUnsafeBytes { raw in
            let bytes = UnsafeRawBufferPointer(rebasing: raw.prefix(length))
            let headerSize = MemoryLayout<rt_msghdr>.size
            var offset = 0
            while offset + headerSize <= bytes.count {
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let messageLength = Int(header.rtm_msglen)
                guard messageLength >= headerSize, offset + messageLength <= bytes.count else { break }
                let parsed = addresses(
                    UnsafeRawBufferPointer(rebasing: bytes[(offset + headerSize)..<(offset + messageLength)]),
                    bits: header.rtm_addrs)
                if let dst = parsed.dst {
                    table[NeighborKey(ip: dst, ifIndex: Int(header.rtm_index))] = Neighbor(
                        mac: parsed.gateway ?? "-", expiry: Int(header.rtm_rmx.rmx_expire), flags: header.rtm_flags)
                }
                offset += messageLength
            }
        }
        return table
    }

    // MARK: Parsing

    /// The IPv4 destination and a rendering of the gateway among the socket
    /// addresses `bits` names.
    private static func addresses(_ bytes: UnsafeRawBufferPointer, bits: Int32) -> (dst: UInt32?, gateway: String?) {
        var dst: UInt32?
        var gateway: String?
        var cursor = 0
        for bit in 0..<RTAX_MAX where bits & (1 << bit) != 0 {
            guard cursor + 2 <= bytes.count else { break }
            let length = Int(bytes[cursor])
            let family = Int32(bytes[cursor + 1])
            guard cursor + length <= bytes.count else { break }
            let flag = Int32(1) << bit
            if flag == RTA_DST, family == AF_INET, length >= 8 {
                dst = (cursor + 4..<cursor + 8).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[$1]) }
            } else if flag == RTA_GATEWAY {
                if family == AF_LINK, length >= 8 {
                    let index = Int(bytes.loadUnaligned(fromByteOffset: cursor + 2, as: UInt16.self))
                    let nameLength = Int(bytes[cursor + 5])
                    let addressLength = Int(bytes[cursor + 6])
                    let start = cursor + 8 + nameLength
                    if addressLength > 0, start + addressLength <= cursor + length {
                        let mac = bytes[start..<start + addressLength].map { String(format: "%02x", $0) }
                            .joined(separator: ":")
                        gateway = "link#\(index) \(mac)"
                    } else {
                        gateway = "link#\(index) (no address, alen=\(addressLength))"
                    }
                } else if family == AF_INET, length >= 8 {
                    let ip = (cursor + 4..<cursor + 8).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[$1]) }
                    gateway = "inet \(ipString(ip))"
                } else {
                    gateway = "family\(family) len=\(length)"
                }
            }
            cursor += length > 0 ? 1 + ((length - 1) | 3) : 4
        }
        return (dst, gateway)
    }

    private static func ipString(_ ip: UInt32) -> String {
        "\(ip >> 24).\(ip >> 16 & 0xff).\(ip >> 8 & 0xff).\(ip & 0xff)"
    }

    private static func ifName(_ index: Int) -> String {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        guard index > 0, if_indextoname(UInt32(index), &name) != nil else { return "if#\(index)" }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static let flagBits: [(Int32, String)] = [
        (RTF_UP, "UP"), (RTF_GATEWAY, "GATEWAY"), (RTF_HOST, "HOST"), (RTF_REJECT, "REJECT"),
        (RTF_DYNAMIC, "DYNAMIC"), (RTF_MODIFIED, "MODIFIED"), (RTF_DONE, "DONE"), (RTF_CLONING, "CLONING"),
        (RTF_XRESOLVE, "XRESOLVE"), (RTF_LLINFO, "LLINFO"), (RTF_STATIC, "STATIC"),
        (RTF_WASCLONED, "WASCLONED"), (RTF_IFSCOPE, "IFSCOPE"), (RTF_ROUTER, "ROUTER"),
        (RTF_DEAD, "DEAD"),
    ]

    private static func flagNames(_ flags: Int32) -> String {
        let names = flagBits.filter { flags & $0.0 != 0 }.map(\.1).joined(separator: ",")
        return "0x\(String(UInt32(bitPattern: flags), radix: 16))<\(names)>"
    }
}
