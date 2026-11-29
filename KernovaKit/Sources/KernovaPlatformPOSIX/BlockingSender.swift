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
/// its own that blocks every signal but the thread's own faults, so no signal ends a send's wait for the far
/// side's room.
final class BlockingSender: Sendable {
    /// Where the sender stands. The thread moves each closure out of its phase as it takes it, so the sender
    /// holds a closure only until its thread takes it.
    private enum Phase: Sendable {
        /// No send in hand.
        case idle
        /// A send handed over, not yet taken.
        case pending(ChunkCursor, @Sendable (ByteStreamError?) -> Void)
        /// The thread is sending.
        case sending
        /// Stopping: the thread runs `then` once it takes it.
        case stopping(@Sendable () -> Void)
        /// The thread took the stop and ended.
        case stopped
    }

    private enum Job {
        case send(ChunkCursor, @Sendable (ByteStreamError?) -> Void)
        case stop(@Sendable () -> Void)
    }

    private let descriptor: Int32
    private let phase = Locked(Phase.idle)
    private let wake = DispatchSemaphore(value: 0)

    /// The signals only the thread's own faults raise — a trap, a bad access — which it leaves deliverable, as
    /// XNU leaves them on its workqueue threads (`workq_threadmask`, xnu-11417.140.69 `bsd/sys/signal.h`). A
    /// thread that blocks them and traps spins at full CPU with no crash report (Darwin 27.2).
    private static var faultSignals: [Int32] {
        #if canImport(Darwin)
        [SIGILL, SIGTRAP, SIGEMT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS]
        #else
        [SIGILL, SIGTRAP, SIGFPE, SIGBUS, SIGSEGV, SIGSYS]
        #endif
    }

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
        phase.withLock { phase in
            guard case .idle = phase else { preconditionFailure("a send while the sender is \(phase)") }
            phase = .pending(cursor, ended)
        }
        wake.signal()
    }

    /// Shuts the socket's write side and starts no send after; `then` runs on the sender's thread once the
    /// send in progress, if any, has returned, and the thread ends. A send not yet taken is dropped unended.
    ///
    /// The write side's shutdown is its own call: Darwin's `shutdown(SHUT_RDWR)` returns `ENOTCONN` without
    /// reaching the write side once the read side has ended (xnu-11417.140.69 `soshutdownlock_final`).
    func stop(then: @escaping @Sendable () -> Void) {
        _ = shutdown(descriptor, Int32(SHUT_WR))
        phase.withLock { phase in
            switch phase {
            case .stopping, .stopped: preconditionFailure("the sender stopped twice")
            case .idle, .pending, .sending: phase = .stopping(then)
            }
        }
        wake.signal()
    }

    private func run() {
        var mask = sigset_t()
        sigfillset(&mask)
        for signal in Self.faultSignals { sigdelset(&mask, signal) }
        pthread_sigmask(SIG_SETMASK, &mask, nil)
        while true {
            wake.wait()
            let job = phase.withLock { phase -> Job? in
                switch phase {
                case .pending(let cursor, let ended):
                    phase = .sending
                    return .send(cursor, ended)
                case .stopping(let then):
                    phase = .stopped
                    return .stop(then)
                case .idle, .sending, .stopped:
                    return nil
                }
            }
            switch job {
            case .send(var cursor, let ended):
                let error = Self.sendAll(&cursor, on: descriptor)
                // Idle before `ended`, which lets the stream hand over its next send.
                phase.withLock { phase in
                    if case .sending = phase { phase = .idle }
                }
                ended(error)
            case .stop(let then):
                return then()
            case nil:
                continue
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
