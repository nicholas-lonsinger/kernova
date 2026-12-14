import Darwin
import Dispatch
import Foundation
import System

/// A watch on one file or directory that calls its handler each time one of
/// the chosen vnode events happens to it, from its arming until its last
/// reference goes.
///
/// Owns the `O_EVTONLY` descriptor it opens: the source's cancel handler,
/// which runs exactly once, closes it, and the watch cancels the source when
/// its last reference goes. The descriptor needs no sandbox scope after the
/// open.
public final class FileSystemObjectWatch: Sendable {
    private let source: any DispatchSourceFileSystemObject

    /// Arms a watch on the existing file or directory at `url` that calls
    /// `handler`, on a queue of Dispatch's, each time one of `events` happens
    /// to it.
    ///
    /// - Throws: the `errno` the open failed with —
    ///   `Errno.noSuchFileOrDirectory` when nothing is at `url`.
    public init(
        at url: URL, events: DispatchSource.FileSystemEvent, handler: @escaping @Sendable () -> Void
    ) throws(Errno) {
        let descriptor = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Errno(rawValue: errno) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        self.source = source
    }

    deinit {
        source.cancel()
    }
}
