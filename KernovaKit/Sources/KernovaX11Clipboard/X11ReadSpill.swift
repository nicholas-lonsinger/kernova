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

// Apple's Dispatch marks `DispatchQueue` `Sendable`; swift-corelibs-libdispatch does not.
#if canImport(Darwin)
import Dispatch
#else
@preconcurrency import Dispatch
#endif
import KernovaSynchronization

/// The chunks of one `INCR` read, written in order to a file of their own off the main actor, then served mapped: the
/// file is unlinked once mapped, so its disk goes when the bytes do, and a process that dies first leaves it to the
/// next launch's reclaim of its staging root.
final class X11ReadSpill: Sendable {
    private let path: String
    private let queue = DispatchQueue(label: "app.kernova.x11.spill")
    /// The open file; nil once finished or discarded.
    private let descriptor: Locked<Int32?>

    /// A new empty file in `directory`, readable by this user alone.
    init(in directory: URL) throws {
        path = directory.appendingPathComponent(UUID().uuidString).path
        let opened = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard opened >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = Locked(opened)
    }

    /// Appends `chunk` behind every chunk before it; `completion` hears whether it was written whole.
    func write(_ chunk: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard let descriptor = descriptor.withLock({ $0 }) else { return completion(false) }
            let written = chunk.withUnsafeBytes { buffer -> Bool in
                var rest = buffer[...]
                while let start = UnsafeRawBufferPointer(rebasing: rest).baseAddress, !rest.isEmpty {
                    let count = Glue.write(descriptor, start, rest.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return false }
                    rest = rest.dropFirst(count)
                }
                return true
            }
            completion(written)
        }
    }

    /// Closes the file once every chunk is written, maps it and unlinks it: `completion` hears its bytes, or nil when
    /// they could not be mapped.
    func finish(_ completion: @escaping @Sendable (Data?) -> Void) {
        queue.async { [self] in
            guard closed() else { return completion(nil) }
            let url = URL(fileURLWithPath: path)
            let bytes = try? Data(contentsOf: url, options: .alwaysMapped)
            unlink(path)
            completion(bytes)
        }
    }

    /// Closes and removes the file once every chunk before is written.
    func discard() {
        queue.async { [self] in
            _ = closed()
            unlink(path)
        }
    }

    /// Closes the file; whether it was open and closed cleanly.
    private func closed() -> Bool {
        guard
            let descriptor = descriptor.withLock({ descriptor in
                defer { descriptor = nil }
                return descriptor
            })
        else { return false }
        return close(descriptor) == 0
    }
}

/// The C library's `write(2)`, which ``X11ReadSpill/write(_:_:)`` shadows.
private enum Glue {
    static func write(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(descriptor, bytes, count)
        #elseif canImport(Glibc)
        Glibc.write(descriptor, bytes, count)
        #else
        Musl.write(descriptor, bytes, count)
        #endif
    }
}
#endif
