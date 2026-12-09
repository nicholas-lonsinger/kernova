#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// Apple's Dispatch marks `DispatchQueue` `Sendable`; swift-corelibs-libdispatch does not, though dispatch
// objects are thread-safe on every platform.
#if canImport(Darwin)
import Dispatch
#else
@preconcurrency import Dispatch
#endif
import CKernovaShims
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaPlatformPOSIX
import KernovaSynchronization

/// Why connecting to the X server failed, naming the step.
public enum X11ConnectFailure: Error, Equatable, Sendable {
    /// `DISPLAY` names no local display, or its socket did not connect.
    case noSocket(String)
    /// The server refused the authorization, with its reason.
    case authorizationRefused(String)
    case missingExtension(String)
    /// A step's answer was not what the protocol says.
    case malformedReply(String)
    /// The server closed the connection, or reading or writing it failed, at a step.
    case closed(String)
    /// A step's answer did not come before the deadline.
    case timedOut(String)
}

/// One connection to the X server of `DISPLAY` over its local socket, with XFIXES and BIG-REQUESTS, handshaken and not
/// yet read past the handshake: ``start(received:ended:)`` hands it to the channel that reads and writes it.
public final class X11Connection: Sendable {
    /// What the handshake learned.
    public let setup: X11Setup
    /// XFIXES' first event code.
    private let xfixesFirstEvent: UInt8
    /// The socket, until it is started.
    private let stream: Locked<POSIXByteStream?>

    /// Connects to `display`, a `DISPLAY` value, presenting the cookie the authority file at `authority` holds for it,
    /// and completes the handshake — setup, XFIXES 5.0, BIG-REQUESTS and the atoms ``X11Atoms`` names — blocking the
    /// caller until it does or until `deadline` from now.
    public init(display: String, authority: String, deadline: CoreDuration) throws(X11ConnectFailure) {
        let number = try Self.displayNumber(display)
        let descriptor = try connectLocalSocket("/tmp/.X11-unix/X\(number)")
        do throws(X11ConnectFailure) {
            let (end, overflow) = kernova_monotonic_nanoseconds().addingReportingOverflow(
                UInt64(clamping: deadline.nanoseconds))
            var handshake = Handshake(descriptor: descriptor, deadline: overflow ? .max : end)
            let cookie = FileManager.default.contents(atPath: authority).flatMap {
                Xauthority.cookie(forDisplay: number, in: $0)
            }
            let (setup, xfixesFirstEvent) = try handshake.run(
                cookie: cookie, conversionProperty: Self.uniqueConversionProperty())
            self.setup = setup
            self.xfixesFirstEvent = xfixesFirstEvent
            do {
                stream = Locked(try POSIXByteStream(adopting: descriptor))
            } catch {
                throw X11ConnectFailure.closed("adopting the socket: \(error)")
            }
        } catch {
            closeDescriptor(descriptor)
            throw error
        }
    }

    deinit {
        stream.withLock { $0 }?.shutdown()
    }

    /// Reads the server's packets from now on: each read's whole packets go to `received`, in order; `ended` hears
    /// once, after the last of them, why the connection ended. Once only: the channel it returns writes the
    /// connection, and ends it.
    public func start(
        received: @escaping @Sendable ([X11Packet]) -> Void, ended: @escaping @Sendable (String) -> Void
    ) -> X11Channel {
        let stream = self.stream.withLock { stream in
            defer { stream = nil }
            return stream
        }
        guard let stream else { preconditionFailure("an X11 connection started twice") }
        return X11Channel(stream: stream, xfixesFirstEvent: xfixesFirstEvent, received: received, ended: ended)
    }

    // MARK: Connecting

    /// A name for ``X11Atoms/property`` no other connection uses: `KERNOVA_SELECTION_` and 16 random lowercase hex
    /// digits.
    private static func uniqueConversionProperty() -> String {
        // Mutter keeps an X11 → Wayland INCR transfer whose requestor has gone: it writes its next chunk on a
        // PropertyDelete of its window and property and has no DestroyNotify case or timer, and a new request starts a
        // transfer beside it (Mutter 51.1 `src/x11/meta-x11-selection-output-stream.c`, `meta-x11-selection.c`). The X
        // server gives a new client the lowest free client index and its resource base from that (`dix/dispatch.c`),
        // so a client restarted after one killed mid-read numbers its windows as the dead one did, and under one fixed
        // property name its next read is fed the stale transfer's chunks: #2282.
        let digits = String(UInt64.random(in: .min ... .max), radix: 16)
        return "KERNOVA_SELECTION_" + String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// The display number of a local `DISPLAY`: `:N`, `unix:N`, either with a screen after a dot.
    private static func displayNumber(_ display: String) throws(X11ConnectFailure) -> Int {
        guard let colon = display.lastIndex(of: ":") else { throw .noSocket("DISPLAY '\(display)' names no display") }
        let host = display[..<colon]
        let number = display[display.index(after: colon)...].prefix { $0 != "." }
        guard host.isEmpty || host == "unix", let value = Int(number), value >= 0 else {
            throw .noSocket("DISPLAY '\(display)' names no local display")
        }
        return value
    }
}

/// A started connection: packets framed in and requests encoded out on one serial queue.
public final class X11Channel: Sendable {
    private let stream: POSIXByteStream
    private let xfixesFirstEvent: UInt8
    private let queue = DispatchQueue(label: "app.kernova.x11")
    private let state: Locked<State>

    private struct State: Sendable {
        let received: @Sendable ([X11Packet]) -> Void
        var ended: (@Sendable (String) -> Void)?
        var outgoing: [Data] = []
        var writing = false
        /// Once every request sent before ``close()`` is written, the connection ends.
        var closing = false
        var inbound = Data()
        var over = false
    }

    fileprivate init(
        stream: POSIXByteStream, xfixesFirstEvent: UInt8, received: @escaping @Sendable ([X11Packet]) -> Void,
        ended: @escaping @Sendable (String) -> Void
    ) {
        self.stream = stream
        self.xfixesFirstEvent = xfixesFirstEvent
        state = Locked(State(received: received, ended: ended))
        stream.start(on: queue) { [weak self] event in self?.handle(event) }
    }

    deinit {
        stream.shutdown()
    }

    /// Sends `requests`, in order after every request sent before.
    public func send(_ requests: [X11Request]) {
        guard !requests.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let bytes = requests.map(X11Wire.encode)
            state.withLock { $0.outgoing += bytes }
            pump()
        }
    }

    /// Ends the connection once every request sent before is written.
    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            state.withLock { $0.closing = true }
            pump()
        }
    }

    private func handle(_ event: ByteStreamEvent) {
        switch event {
        case .received(let bytes):
            let (packets, received) = state.withLock { state -> ([X11Packet], (@Sendable ([X11Packet]) -> Void)?) in
                guard !state.over else { return ([], nil) }
                state.inbound.append(bytes)
                return (frame(&state.inbound), state.received)
            }
            if !packets.isEmpty { received?(packets) }
            stream.readMore()
        case .ended(.eof):
            finish("the server closed the connection")
        case .ended(.failed(let error)):
            finish("reading failed: \(error)")
        }
    }

    /// The whole packets at the front of `inbound`, which keeps what is left.
    private func frame(_ inbound: inout Data) -> [X11Packet] {
        var packets: [X11Packet] = []
        var offset = inbound.startIndex
        while inbound.endIndex - offset >= 32 {
            let length = X11Wire.packetLength(header: inbound[offset..<offset + 8])
            guard inbound.endIndex - offset >= length else { break }
            packets.append(
                X11Wire.packet(inbound.subdata(in: offset..<offset + length), xfixesFirstEvent: xfixesFirstEvent))
            offset += length
        }
        inbound.removeSubrange(inbound.startIndex..<offset)
        return packets
    }

    /// Writes what is queued, one write at a time, and ends the connection once a close finds nothing left to write.
    private func pump() {
        enum Next {
            case write([Data])
            case finish
        }
        let next = state.withLock { state -> Next? in
            guard !state.writing, !state.over else { return nil }
            guard !state.outgoing.isEmpty else { return state.closing ? .finish : nil }
            state.writing = true
            defer { state.outgoing = [] }
            return .write(state.outgoing)
        }
        switch next {
        case .write(let chunks):
            stream.write(chunks) { [weak self] error in
                guard let self else { return }
                state.withLock { $0.writing = false }
                if let error { return finish("writing failed: \(error)") }
                pump()
            }
        case .finish:
            finish("closed by this client")
        case nil:
            break
        }
    }

    private func finish(_ reason: String) {
        let ended = state.withLock { state -> (@Sendable (String) -> Void)? in
            guard !state.over else { return nil }
            state.over = true
            defer { state.ended = nil }
            return state.ended
        }
        guard let ended else { return }
        stream.shutdown()
        ended(reason)
    }
}

/// A close-on-exec stream socket connected to the local socket at `path`, blocking until it is.
private func connectLocalSocket(_ path: String) throws(X11ConnectFailure) -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    #if canImport(Darwin)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    #endif
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .noSocket("\(path) is too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    #if canImport(Darwin)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    #elseif canImport(Glibc)
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    #else
    let descriptor = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)
    #endif
    guard descriptor >= 0 else { throw .noSocket("socket: errno \(errno)") }
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        let error = errno
        close(descriptor)
        throw .noSocket("\(path): errno \(error)")
    }
    #if canImport(Darwin)
    // Darwin has no `SOCK_CLOEXEC` or `MSG_NOSIGNAL`.
    var on: Int32 = 1
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    else {
        let error = errno
        close(descriptor)
        throw .noSocket("\(path): errno \(error)")
    }
    #endif
    return descriptor
}

/// `close(2)`, which `X11Connection.close()` shadows.
private func closeDescriptor(_ descriptor: Int32) {
    close(descriptor)
}

/// The handshake's blocking exchange, each read waiting no later than the one deadline.
private struct Handshake {
    let descriptor: Int32
    /// On `kernova_monotonic_nanoseconds`.
    let deadline: UInt64
    private var sent: UInt64 = 0

    init(descriptor: Int32, deadline: UInt64) {
        self.descriptor = descriptor
        self.deadline = deadline
    }

    /// The handshake, interning ``X11Atoms/property`` as `conversionProperty`.
    mutating func run(
        cookie: (name: Data, data: Data)?, conversionProperty: String
    ) throws(X11ConnectFailure) -> (X11Setup, UInt8) {
        let names = X11Atoms.names(conversionProperty: conversionProperty)
        try write(
            X11Wire.setupRequest(authorizationName: cookie?.name ?? Data(), data: cookie?.data ?? Data()), "setup")
        let header = try read(8, "setup")
        let body = try read(4 * (Int(header[header.startIndex + 6]) | Int(header[header.startIndex + 7]) << 8), "setup")
        let root: X11Window
        let resourceBase: UInt32
        let resourceMask: UInt32
        switch X11Wire.setupReply(header: header, body: body) {
        case .accepted(let window, let base, let mask):
            (root, resourceBase, resourceMask) = (window, base, mask)
        case .refused(let reason), .authenticate(let reason):
            throw .authorizationRefused(reason)
        case nil:
            throw .malformedReply("setup")
        }

        try request([.queryExtension("XFIXES"), .queryExtension("BIG-REQUESTS")], "extensions")
        guard let xfixes = X11Wire.extensionPresent(try reply("XFIXES")) else { throw .missingExtension("XFIXES") }
        guard let bigRequests = X11Wire.extensionPresent(try reply("BIG-REQUESTS")) else {
            throw .missingExtension("BIG-REQUESTS")
        }

        try request(
            [
                .xfixesQueryVersion(xfixes: xfixes.opcode, major: 5, minor: 0),
                .bigRequestsEnable(bigRequests: bigRequests.opcode),
            ] + names.map(X11Request.internAtom), "extensions and atoms")
        guard let version = X11Wire.xfixesMajorVersion(try reply("XFIXES QueryVersion")) else {
            throw .malformedReply("XFIXES QueryVersion")
        }
        guard version >= 1 else { throw .missingExtension("XFIXES 1, which tracks selections") }
        guard let maximum = X11Wire.bigRequestsMaximum(try reply("BigReqEnable")) else {
            throw .malformedReply("BigReqEnable")
        }
        guard maximum >= X11SelectionEngine.leastMaximumRequestBytes else {
            throw .missingExtension(
                "BIG-REQUESTS of \(X11SelectionEngine.leastMaximumRequestBytes) bytes, not \(maximum)")
        }
        var interned: [X11Atom] = []
        for name in names {
            guard let atom = X11Wire.internedAtom(try reply("InternAtom \(name)")), atom != .none else {
                throw .malformedReply("InternAtom \(name)")
            }
            interned.append(atom)
        }
        guard let atoms = X11Atoms(interned: interned, conversionProperty: conversionProperty) else {
            throw .malformedReply("InternAtom")
        }
        let setup = X11Setup(
            root: root, resourceBase: resourceBase, resourceMask: resourceMask, maximumRequestBytes: maximum,
            xfixes: xfixes.opcode, atoms: atoms, requestsSent: sent)
        return (setup, xfixes.firstEvent)
    }

    private mutating func request(_ requests: [X11Request], _ step: String) throws(X11ConnectFailure) {
        sent += UInt64(requests.count)
        try write(requests.reduce(into: Data()) { $0 += X11Wire.encode($1) }, step)
    }

    /// The next reply; an error packet in its place fails `step`, and an event is skipped.
    private func reply(_ step: String) throws(X11ConnectFailure) -> Data {
        while true {
            var packet = try read(32, step)
            switch packet[packet.startIndex] {
            case 0:
                throw .malformedReply("\(step): error \(packet[packet.startIndex + 1])")
            case 1:
                packet += try read(X11Wire.packetLength(header: packet) - 32, step)
                return packet
            default:
                continue
            }
        }
    }

    private func write(_ bytes: Data, _ step: String) throws(X11ConnectFailure) {
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            try wait(for: Int16(POLLOUT), step)
            let written = bytes[offset...].withUnsafeBytes { buffer in
                #if canImport(Darwin)
                send(descriptor, buffer.baseAddress, buffer.count, 0)
                #else
                send(descriptor, buffer.baseAddress, buffer.count, Int32(MSG_NOSIGNAL))
                #endif
            }
            guard written >= 0 || errno == EINTR || errno == EAGAIN else { throw .closed("\(step): errno \(errno)") }
            offset += max(written, 0)
        }
    }

    private func read(_ count: Int, _ step: String) throws(X11ConnectFailure) -> Data {
        var bytes = Data(count: count)
        var filled = 0
        while filled < count {
            try wait(for: Int16(POLLIN), step)
            let got = bytes.withUnsafeMutableBytes { buffer in
                recv(descriptor, buffer.baseAddress.map { $0 + filled }, count - filled, Int32(MSG_DONTWAIT))
            }
            if got == 0 { throw .closed("\(step): the server closed the connection") }
            guard got > 0 || errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK else {
                throw .closed("\(step): errno \(errno)")
            }
            filled += max(got, 0)
        }
        return bytes
    }

    /// Waits for the socket to turn ready for `events`, no later than the deadline.
    private func wait(for events: Int16, _ step: String) throws(X11ConnectFailure) {
        while true {
            let now = kernova_monotonic_nanoseconds()
            guard now < deadline else { throw .timedOut(step) }
            var descriptor = pollfd(fd: self.descriptor, events: events, revents: 0)
            let milliseconds = Int32(clamping: (deadline - now + 999_999) / 1_000_000)
            let ready = poll(&descriptor, 1, milliseconds)
            if ready > 0 { return }
            guard ready == 0 || errno == EINTR else { throw .closed("\(step): poll errno \(errno)") }
        }
    }
}

#endif
