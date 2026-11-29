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
import KernovaAgentRuntime
import KernovaSynchronization

/// A `ByteStream` over a connected stream socket, reading without blocking and waiting through
/// `SocketReadiness` whenever the socket has nothing to read. How it sends is its ``SendMode``. The host's
/// streams to its guests, and each agent's stream to the host.
///
/// A write to a socket the far side closed fails with `EPIPE` and never raises SIGPIPE: Darwin sets
/// `SO_NOSIGPIPE` on the socket, Linux passes `MSG_NOSIGNAL` to each `sendmsg`.
public final class POSIXByteStream: ByteStream {
    /// How a stream's writes wait for the socket to take more.
    public enum SendMode: Sendable {
        /// Non-blocking `sendmsg(2)` on the start queue, waiting through `SocketReadiness` for the socket to
        /// turn writable.
        case nonBlocking
        /// Blocking `sendmsg(2)` on a thread of the stream's own, so a send waits in the kernel for the far
        /// side's room.
        case blocking
    }

    private let descriptor: Int32
    private let readiness: SocketReadiness
    /// The thread a `.blocking` stream sends on; nil for `.nonBlocking`.
    private let sender: BlockingSender?
    private let released: (@Sendable () -> Void)?
    private let state: Locked<State>

    private struct PendingWrite: Sendable {
        /// What is left to send, for a non-blocking stream; a blocking stream's sender holds its own.
        var cursor: ChunkCursor?
        var completion: @Sendable (ByteStreamError?) -> Void
    }

    private struct State: Sendable {
        var queue: DispatchQueue?
        var handler: (@Sendable (ByteStreamEvent) -> Void)?
        var registration: SocketReadiness.Registration?
        /// Between a `.received` and `readMore()`, and once the read side ended.
        var readSuspended = false
        var pendingWrite: PendingWrite?
        var endDelivered = false
        var isShutDown = false
        /// What still runs before the descriptor closes: the registration's cancel, the shutdown delivery, and
        /// a blocking stream's sender returning from its last send.
        var releasesOutstanding = 0
        var buffer = [UInt8](repeating: 0, count: ByteStreamLimits.maxReceive)
    }

    /// Takes ownership of `descriptor`, a connected stream socket, and puts it in close-on-exec mode, so no
    /// child process the agent execs inherits the connection, and in the blocking mode `sends` names. Throws
    /// the OS's error, closing nothing, when the descriptor is not a socket or refuses either mode, or when
    /// `SocketReadiness` or a blocking stream's sender cannot start.
    ///
    /// `released` runs once the descriptor is closed and the stream holds nothing more: on the start queue
    /// after `shutdown()`, or inside `shutdown()` when the stream was never started.
    public init(
        adopting descriptor: Int32, sends: SendMode = .nonBlocking, released: (@Sendable () -> Void)? = nil
    ) throws(ByteStreamError) {
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &length) == 0 else { throw .system(errno) }
        let flags = fcntl(descriptor, F_GETFL)
        let modeFlags = sends == .nonBlocking ? flags | O_NONBLOCK : flags & ~O_NONBLOCK
        guard flags >= 0, fcntl(descriptor, F_SETFL, modeFlags) == 0 else { throw .system(errno) }
        let descriptorFlags = fcntl(descriptor, F_GETFD)
        guard descriptorFlags >= 0, fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0 else {
            throw .system(errno)
        }
        #if canImport(Darwin)
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw .system(errno) }
        #endif
        readiness = try SocketReadiness.shared()
        // Last: nothing after it throws, so a sender that started is never left running.
        sender = sends == .blocking ? try BlockingSender(sendingOn: descriptor) : nil
        self.descriptor = descriptor
        self.released = released
        state = Locked(State())
    }

    /// Begins reading on `queue`, where every read, readiness and completion runs.
    public func start(on queue: DispatchQueue, _ handler: @escaping @Sendable (ByteStreamEvent) -> Void) {
        let shutBeforeStart = state.withLock { state -> Bool in
            precondition(state.queue == nil, "a stream started twice")
            state.queue = queue
            guard !state.isShutDown else { return true }
            state.handler = handler
            state.registration = readiness.register(descriptor, queue: queue) { [self] ready in
                if ready.contains(.read) { readReady() }
                if ready.contains(.write) { writeReady() }
            }
            return false
        }
        queue.async { [self] in
            if shutBeforeStart { handler(.ended(.failed(.shutDown))) } else { readReady() }
        }
    }

    /// Reads again after a `.received`.
    public func readMore() {
        let queue = state.withLock { state -> DispatchQueue? in
            guard state.readSuspended, !state.endDelivered, !state.isShutDown else { return nil }
            state.readSuspended = false
            return state.queue
        }
        queue?.async { [self] in readReady() }
    }

    /// A non-blocking stream sends at once, on the caller's thread, what the socket accepts, and the rest on
    /// the start queue as it drains; a blocking stream hands the write to its sender. Completes on the start
    /// queue.
    public func write(_ chunks: [Data], _ completion: @escaping @Sendable (ByteStreamError?) -> Void) {
        let refused = state.withLock { state -> (DispatchQueue, ByteStreamError)? in
            guard let queue = state.queue else { preconditionFailure("a write before start") }
            if state.isShutDown { return (queue, .shutDown) }
            precondition(state.pendingWrite == nil, "a second write while one is outstanding")
            if let sender {
                state.pendingWrite = PendingWrite(completion: completion)
                // Under the lock, so no send is handed over after `shutdown()` stops the sender.
                sender.send(ChunkCursor(chunks)) { [self] error in blockingSendEnded(error) }
            } else {
                state.pendingWrite = PendingWrite(cursor: ChunkCursor(chunks), completion: completion)
            }
            return nil
        }
        if let (queue, error) = refused {
            return queue.async { completion(error) }
        }
        if sender == nil { writeReady() }
    }

    /// Shuts the socket both ways, cancels the registration, stops a blocking stream's sender, and closes the
    /// descriptor once the registration no longer watches it, the sender has returned from its last send and
    /// the final deliveries have run.
    public func shutdown() {
        let actions = state.withLock { state -> (DispatchQueue?, @Sendable () -> Void)? in
            guard !state.isShutDown else { return nil }
            state.isShutDown = true
            guard let queue = state.queue, let registration = state.registration else {
                // Never started: nothing was written, so the sender made no call on the descriptor.
                sender?.stop {}
                Glue.shutdownSocket(descriptor)
                close(descriptor)
                return (nil, { [released] in released?() })
            }
            // First: it shuts the write side, which `SHUT_RDWR` skips on Darwin once the read side has ended.
            sender?.stop { queue.async { [self] in release() } }
            Glue.shutdownSocket(descriptor)
            registration.cancel { [self] in release() }
            state.releasesOutstanding = sender == nil ? 2 : 3
            let completion = state.pendingWrite?.completion
            state.pendingWrite = nil
            let handler = state.endDelivered ? nil : state.handler
            state.endDelivered = true
            return (
                queue,
                { [self] in
                    completion?(.shutDown)
                    handler?(.ended(.failed(.shutDown)))
                    release()
                }
            )
        }
        guard let (queue, deliver) = actions else { return }
        if let queue { queue.async(execute: deliver) } else { deliver() }
    }

    // MARK: Reading and writing

    /// Reads once, waiting for readiness when the socket has nothing yet. `MSG_DONTWAIT` keeps the read from
    /// blocking whatever the descriptor's mode.
    private func readReady() {
        let event = state.withLock { state -> (ByteStreamEvent, @Sendable (ByteStreamEvent) -> Void)? in
            guard !state.isShutDown, !state.endDelivered, !state.readSuspended, let handler = state.handler
            else { return nil }
            let read = state.buffer.withUnsafeMutableBytes { buffer in
                let count = recv(descriptor, buffer.baseAddress, buffer.count, Int32(MSG_DONTWAIT))
                return (count: count, error: count < 0 ? errno : 0)
            }
            let event: ByteStreamEvent
            if read.count > 0 {
                event = .received(Data(state.buffer[0..<read.count]))
            } else if read.count == 0 {
                event = .ended(.eof)
            } else if read.error == EAGAIN || read.error == EWOULDBLOCK || read.error == EINTR {
                state.registration?.arm(.read)
                return nil
            } else {
                event = .ended(.failed(.system(read.error)))
            }
            state.readSuspended = true
            if case .ended = event { state.endDelivered = true }
            return (event, handler)
        }
        if let (event, handler) = event { handler(event) }
    }

    /// A non-blocking stream's send: writes what the pending write still holds, waiting for readiness when the
    /// socket takes no more; completes it once written or failed.
    private func writeReady() {
        let next = state.withLock { state -> (DispatchQueue, @Sendable () -> Void)? in
            guard !state.isShutDown, var pending = state.pendingWrite, var cursor = pending.cursor,
                let queue = state.queue
            else { return nil }
            var failure: ByteStreamError?
            while !cursor.isSent {
                guard let error = cursor.send(on: descriptor) else { continue }
                if error == EINTR { continue }
                if error == EAGAIN || error == EWOULDBLOCK { break }
                failure = .system(error)
                break
            }
            guard failure != nil || cursor.isSent else {
                pending.cursor = cursor
                state.pendingWrite = pending
                state.registration?.arm(.write)
                return nil
            }
            state.pendingWrite = nil
            let completion = pending.completion
            let result = failure
            return (queue, { completion(result) })
        }
        guard let (queue, completion) = next else { return }
        queue.async(execute: completion)
    }

    /// A blocking stream's send returned, on its sender's thread: completes the pending write on the start
    /// queue, unless `shutdown()` already did.
    private func blockingSendEnded(_ error: ByteStreamError?) {
        let next = state.withLock { state -> (DispatchQueue, @Sendable (ByteStreamError?) -> Void)? in
            guard let pending = state.pendingWrite, let queue = state.queue else { return nil }
            state.pendingWrite = nil
            return (queue, pending.completion)
        }
        guard let (queue, completion) = next else { return }
        queue.async { completion(error) }
    }

    /// The registration's cancel, the shutdown delivery or the sender's end ran; the last closes the
    /// descriptor and drops the handler and registration, after the lock is released, then reports the release.
    private func release() {
        let dropped = state.withLock { state -> (Any?, Any?)? in
            state.releasesOutstanding -= 1
            guard state.releasesOutstanding == 0 else { return nil }
            close(descriptor)
            defer {
                state.handler = nil
                state.registration = nil
            }
            return (state.handler, state.registration)
        }
        guard dropped != nil else { return }
        released?()
    }
}

/// Where a write stands among its chunks: the chunk its next byte comes from, and the offset within it.
struct ChunkCursor: Sendable {
    private let chunks: [Data]
    private var index = 0
    private var offset = 0

    /// A write of `chunks`' bytes, in order.
    init(_ chunks: [Data]) {
        self.chunks = chunks.filter { !$0.isEmpty }
    }

    /// Every byte has been sent.
    var isSent: Bool { index == chunks.count }

    /// One `sendmsg(2)` of what is left on `descriptor`, moving past what it took; the `errno` it failed with,
    /// or nil.
    mutating func send(on descriptor: Int32) -> Int32? {
        let sent = Glue.send(descriptor, chunks, from: index, offset: offset)
        guard sent.count >= 0 else { return sent.error }
        var remaining = sent.count
        while remaining > 0 {
            let left = chunks[index].count - offset
            if remaining >= left {
                remaining -= left
                index += 1
                offset = 0
            } else {
                offset += remaining
                remaining = 0
            }
        }
        return nil
    }
}

/// The calls whose spelling differs between Darwin and Linux.
private enum Glue {
    static func shutdownSocket(_ descriptor: Int32) {
        _ = shutdown(descriptor, Int32(SHUT_RDWR))
    }

    /// `sendmsg` of up to 64 chunks from `index`, the first from `offset`, and the `errno` it set; never
    /// raises SIGPIPE.
    static func send(_ descriptor: Int32, _ chunks: [Data], from index: Int, offset: Int) -> (count: Int, error: Int32)
    {
        var vectors: [iovec] = []
        vectors.reserveCapacity(64)
        return pin(chunks[index..<min(chunks.count, index + 64)], offset: offset, &vectors) { vectors in
            var message = msghdr()
            message.msg_iov = vectors.baseAddress
            message.msg_iovlen = numericCast(vectors.count)
            #if canImport(Darwin)
            let count = sendmsg(descriptor, &message, 0)
            #else
            let count = sendmsg(descriptor, &message, Int32(MSG_NOSIGNAL))
            #endif
            return (count, count < 0 ? errno : 0)
        }
    }

    /// Calls `body` with one iovec per chunk — non-empty, the first starting at `offset` — each pinned for
    /// the call.
    private static func pin<Result>(
        _ chunks: ArraySlice<Data>, offset: Int, _ vectors: inout [iovec],
        _ body: (UnsafeMutableBufferPointer<iovec>) -> Result
    ) -> Result {
        guard let first = chunks.first else {
            return vectors.withUnsafeMutableBufferPointer { body($0) }
        }
        return first.withUnsafeBytes { bytes in
            vectors.append(
                iovec(
                    iov_base: bytes.baseAddress.map { UnsafeMutableRawPointer(mutating: $0 + offset) },
                    iov_len: bytes.count - offset))
            return pin(chunks.dropFirst(), offset: 0, &vectors, body)
        }
    }
}
#endif
