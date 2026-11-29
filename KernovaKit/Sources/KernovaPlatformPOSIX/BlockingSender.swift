#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Apple's Dispatch marks `DispatchSemaphore` `Sendable`; swift-corelibs-libdispatch does not, though dispatch
// objects are thread-safe on every platform.
#if canImport(Darwin)
import Dispatch
#else
@preconcurrency import Dispatch
#endif
import KernovaAgentRuntime
import KernovaSynchronization

/// Sends a `.blocking` ``POSIXByteStream``'s writes, one at a time, with blocking `sendmsg(2)` on a thread of
/// its own that blocks every signal it can, so no signal ends a send's wait for the far side's room.
final class BlockingSender: Sendable {
    private struct State: Sendable {
        var send: (cursor: ChunkCursor, ended: @Sendable (ByteStreamError?) -> Void)?
        var stop: (@Sendable () -> Void)?
    }

    private enum Job {
        case send(ChunkCursor, @Sendable (ByteStreamError?) -> Void)
        case stop(@Sendable () -> Void)
    }

    private let descriptor: Int32
    private let state = Locked(State())
    private let wake = DispatchSemaphore(value: 0)

    /// Starts the thread that sends on `descriptor`, a blocking socket, until ``stop(then:)``. Throws the
    /// error number `pthread_create` failed with.
    init(sendingOn descriptor: Int32) throws(ByteStreamError) {
        self.descriptor = descriptor
        let started = DetachedThread.start { [self] in run() }
        guard started == 0 else { throw .system(started) }
    }

    /// Sends every byte `cursor` has left, then calls `ended` on the sender's thread with nil, or the error the
    /// send failed with. One send at a time, and none after ``stop(then:)``.
    func send(_ cursor: ChunkCursor, _ ended: @escaping @Sendable (ByteStreamError?) -> Void) {
        state.withLock { state in
            precondition(state.send == nil, "a second send while one is outstanding")
            precondition(state.stop == nil, "a send after the sender stopped")
            state.send = (cursor, ended)
        }
        wake.signal()
    }

    /// Shuts the socket's write side and starts no send after; `then` runs on the sender's thread once the
    /// send in progress, if any, has returned, and the thread ends. A send not yet started is dropped
    /// unended.
    ///
    /// The write side's shutdown is its own call: Darwin's `shutdown(SHUT_RDWR)` returns `ENOTCONN` without
    /// reaching the write side once the read side has ended (xnu-11417.140.69 `soshutdownlock_final`).
    func stop(then: @escaping @Sendable () -> Void) {
        _ = shutdown(descriptor, Int32(SHUT_WR))
        state.withLock { $0.stop = then }
        wake.signal()
    }

    private func run() {
        var all = sigset_t()
        sigfillset(&all)
        pthread_sigmask(SIG_SETMASK, &all, nil)
        while true {
            wake.wait()
            let job = state.withLock { state -> Job? in
                defer { state.send = nil }
                if let stop = state.stop { return .stop(stop) }
                return state.send.map { .send($0.cursor, $0.ended) }
            }
            switch job {
            case .stop(let then): return then()
            case .send(var cursor, let ended): ended(Self.sendAll(&cursor, on: descriptor))
            case nil: continue
            }
        }
    }

    private static func sendAll(_ cursor: inout ChunkCursor, on descriptor: Int32) -> ByteStreamError? {
        while !cursor.isSent {
            if let error = cursor.send(on: descriptor), error != EINTR { return .system(error) }
        }
        return nil
    }
}
#endif
