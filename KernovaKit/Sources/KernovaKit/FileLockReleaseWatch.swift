import Darwin
import Dispatch
import Foundation
import System

/// A watch on one file or directory that calls its handler each time a
/// `flock(2)` lock on it is released, from its arming until its last
/// reference goes.
///
/// The kernel's `NOTE_FUNLOCK`, which `man 2 kqueue` documents as "the file
/// was unlocked by calling flock(2) or close(2)": a holder's `LOCK_UN`, its
/// close and its exit each raise it
/// (docs/research/2026-12-03-vz-backing-file-locks.md), on a directory as on
/// a file. Taking a lock raises nothing, so whether one is held is the
/// caller's to ask once the watch is armed.
public final class FileLockReleaseWatch: Sendable {
    private let source: any DispatchSourceFileSystemObject

    /// Arms a watch on the existing file or directory at `url` that calls
    /// `released`, on a queue of Dispatch's, each time a lock on it is
    /// released.
    ///
    /// - Throws: the `errno` the open failed with —
    ///   `Errno.noSuchFileOrDirectory` when nothing is at `url`.
    public init(at url: URL, released: @escaping @Sendable () -> Void) throws(Errno) {
        let descriptor = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Errno(rawValue: errno) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .funlock)
        source.setEventHandler(handler: released)
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        self.source = source
    }

    deinit {
        source.cancel()
    }
}
