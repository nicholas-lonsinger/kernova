#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import KernovaPortableTestSupport
import KernovaStaging
import Testing

@Suite("ProcessStagingRoot")
struct ProcessStagingRootTests {
    private let scratch: PortableScratchDirectory

    init() throws {
        scratch = try PortableScratchDirectory(prefix: "ProcessStagingRootTests")
    }

    /// Whether the OS refuses an exclusive `flock(2)` of `path` on an open file description of this test's own,
    /// because another description holds a lock on it.
    private func isLockedElsewhere(_ path: String) throws -> Bool {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            #expect(failure == EWOULDBLOCK)
            return true
        }
        flock(descriptor, LOCK_UN)
        return false
    }

    @Test("a live root removed from outside is re-claimed under the same name, locked, and staged into")
    func removedLiveRootIsReclaimed() throws {
        let root = ProcessStagingRoot(parent: scratch.url.appendingPathComponent("staging", isDirectory: true))
        let staged = root.url.appendingPathComponent("host-vm/generation", isDirectory: true)
        try root.createDirectory(at: staged)
        try FileManager.default.removeItem(at: root.url)

        try root.createDirectory(at: staged)

        #expect(try isLockedElsewhere(root.url.path))
        #expect(FileManager.default.fileExists(atPath: staged.path))
    }
}
#endif
