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

/// An exclusive `flock(2)` lock on one file or directory, held from a
/// successful acquire until the lock is deinitialized, which releases it
/// before returning.
///
/// `flock(2)` shares a lock only through `dup(2)` or `fork(2)`, and each
/// acquire is a separate `open`, so a second acquire of the same path from this
/// process is refused exactly as another process's is. The kernel releases the
/// lock when its process exits, a crash included, and the descriptor is close-on-exec so a spawned
/// child never keeps it past the parent — both observed on Darwin in "`F_GETLK` sees another process's `flock`"
/// (docs/research/2026-09-24-file-coordination-rename-and-flock.md), and on Linux what its flock(2) states of a lock
/// on an open file description.
public final class ExclusiveFileLock: Sendable {
    /// The open descriptor the lock rides on.
    let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        // `close` alone frees the lock only with the last reference to the
        // open file description, and a child any thread is spawning holds
        // one until its exec, close-on-exec notwithstanding; `LOCK_UN` frees
        // it for every reference
        // (docs/research/2026-10-07-a-spawning-child-holds-a-cloexec-flock-until-exec.md).
        let unlocked = flock(descriptor, LOCK_UN)
        assert(unlocked == 0, "flock(LOCK_UN) failed: errno \(errno)")
        close(descriptor)
    }

    /// Takes the lock on the existing file or directory at `url` without
    /// waiting.
    ///
    /// - Returns: `nil` when another open file description already holds a lock
    ///   on it, this process's own included.
    /// - Throws: the `errno` the open failed with — `ENOENT` when nothing is at
    ///   `url`.
    public static func tryAcquire(at url: URL) throws(POSIXError) -> ExclusiveFileLock? {
        try tryAcquire(open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC))
    }

    /// Takes the lock on the file at `url` without waiting, first creating it
    /// empty and owner-only when nothing is there.
    ///
    /// - Returns: `nil` when another open file description already holds a lock
    ///   on it, this process's own included.
    /// - Throws: the `errno` the open failed with.
    public static func tryAcquire(creatingFileAt url: URL) throws(POSIXError) -> ExclusiveFileLock? {
        try tryAcquire(open(url.path, O_RDONLY | O_CREAT | O_NONBLOCK | O_CLOEXEC, 0o600))
    }

    /// Locks what an open returned, without waiting, closing it again when another open file description holds a
    /// lock on it.
    private static func tryAcquire(_ descriptor: Int32) throws(POSIXError) -> ExclusiveFileLock? {
        guard descriptor >= 0 else { throw POSIXError(errno: errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(descriptor)
            if failure == EWOULDBLOCK { return nil }
            throw POSIXError(errno: failure)
        }
        return ExclusiveFileLock(descriptor: descriptor)
    }
}

extension POSIXError {
    /// The failure the `errno` value `code` names.
    init(errno code: Int32) {
        self.init(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
#endif
