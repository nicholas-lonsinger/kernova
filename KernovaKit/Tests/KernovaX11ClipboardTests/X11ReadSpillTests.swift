#if canImport(Darwin) || os(Linux)
import Foundation
@testable import KernovaX11Clipboard
import Testing

/// ``X11ReadSpill`` as an `INCR` read uses it: chunks queued behind one another, then mapped; the bytes expected are
/// built apart from it.
@Suite("X11 read spill")
struct X11ReadSpillTests {
    @Test("Chunks of awkward sizes map back as their concatenation, and the spill leaves no file")
    func mapsChunksInOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "x11-spill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // One byte, either side of a page, Mutter's chunk (16,776,812 bytes), and a mebibyte and three.
        let sizes = [1, 4_095, 4_096, 4_097, 16_776_812, 7, (1 << 20) + 3]
        let chunks = sizes.enumerated().map { index, size in
            Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index &* 97 &+ $0 >> 8) })
        }
        var expected = Data()
        for chunk in chunks { expected.append(chunk) }

        let spill = try X11ReadSpill(in: directory)
        let written = WrittenChunks()
        for chunk in chunks { spill.write(chunk) { written.append($0) } }
        let mapped = await withCheckedContinuation { continuation in
            spill.finish { continuation.resume(returning: $0) }
        }
        #expect(written.all == Array(repeating: true, count: chunks.count))
        #expect(mapped?.count == expected.count)
        #expect(mapped == expected)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        let discarded = try X11ReadSpill(in: directory)
        discarded.write(chunks[1]) { written.append($0) }
        discarded.discard()
        // The discard runs behind the write: the write's completion is the last before it.
        await withCheckedContinuation { continuation in
            discarded.write(chunks[0]) { _ in continuation.resume() }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}

/// The spill's write completions, which arrive on its queue.
private final class WrittenChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Bool] = []

    func append(_ written: Bool) {
        lock.lock()
        results.append(written)
        lock.unlock()
    }

    var all: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return results
    }
}
#endif
