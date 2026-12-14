import Foundation
import KernovaStaging
import KernovaTestSupport
import Testing

@testable import KernovaKit

@Suite("FileSystemObjectWatch", .caseScoped)
struct FileSystemObjectWatchTests {
    private let scratch = TestScratchDirectory(prefix: "FileSystemObjectWatchTests")

    @Test("Letting go of a lock on a directory raises the watch armed on it")
    func directoryLockReleaseRaisesTheWatch() async throws {
        let directory = scratch.url
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var lock = try ExclusiveFileLock.tryAcquire(at: directory)
        try #require(lock != nil)
        let (releases, continuation) = AsyncStream.makeStream(of: Void.self)
        let watch = try FileSystemObjectWatch(at: directory, events: .funlock) { continuation.yield() }

        lock = nil

        let released = try await Backstop("the watch's release").run {
            for await _ in releases { return true }
            return false
        }
        #expect(released)
        withExtendedLifetime(watch) {}
    }
}
