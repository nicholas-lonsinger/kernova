import AppKit
import Foundation
import KernovaStaging
import KernovaTestSupport
import Testing

@testable import KernovaPasteboard

/// A launch's reclaim of exited processes' clipboard staging, over a fake clipboard whose sandbox counts the grants
/// each read of a file URL takes as a Mac does.
@Suite("ClipboardStagingRetirement", .caseScoped)
@MainActor
struct ClipboardStagingRetirementTests {
    private let scratch = TestScratchDirectory(prefix: "clipboard-staging-retirement")

    /// The scratch directory, its links resolved, so a path under it counts its grants under one name whether or not
    /// its file still exists.
    private func base() throws -> URL {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
        return scratch.url.resolvingSymlinksInPath()
    }

    /// A file named `name` under `directory`, made now.
    private func file(_ name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    /// Reclaims, as a launch does, every staging root under `parent` that no process holds, `clipboard`'s items
    /// naming a file in one withdrawn first; returns once the roots are gone.
    private func reclaim(under parent: URL, clipboard: FakePasteboard) async {
        let root = ProcessStagingRoot(
            parent: parent,
            retirement: ClipboardStagingRetirement(ledger: ClipboardWriteLedger(), pasteboard: { clipboard }))
        await withCheckedContinuation { finished in root.reclaimAbandonedRoots { finished.resume() } }
    }

    @Test("A launch's reclaim leaves a Finder copy on the clipboard as it stands, reading none of its file URLs")
    func finderCopyStaysUnread() async throws {
        let base = try base()
        let parent = base.appendingPathComponent("staging")
        _ = try file("landed.txt", in: parent.appendingPathComponent(UUID().uuidString))
        let copied = [
            try file("a.txt", in: base.appendingPathComponent("copied")),
            try file("b.txt", in: base.appendingPathComponent("copied")),
        ]
        let clipboard = FakePasteboard()
        clipboard.setFiles(copied)
        let copiedAt = clipboard.changeCount

        await reclaim(under: parent, clipboard: clipboard)

        #expect(clipboard.changeCount == copiedAt)
        #expect(!clipboard.residentReads.contains(.fileURL))
    }

    @Test(
        "A launch's reclaim withdraws an exited process's marked items whole, pasted or not, and writes the rest again holding no grant"
    )
    func exitedProcessItemsAreWithdrawnUngranted() async throws {
        let base = try base()
        let parent = base.appendingPathComponent("staging")
        let abandoned = parent.appendingPathComponent(UUID().uuidString)
        let landed = try file("landed.txt", in: abandoned.appendingPathComponent("host"))
        let copied = try file("copied.txt", in: base.appendingPathComponent("copied"))
        let marker = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.stagingRootMarkerUTI)
        let root = Data(abandoned.lastPathComponent.utf8)
        let clipboard = FakePasteboard()
        clipboard.setItems([
            [(type: marker, data: root), (type: .fileURL, data: Data(landed.absoluteString.utf8))],
            [(type: marker, data: root), (type: .string, data: Data("unpasted.txt".utf8))],
            [(type: .fileURL, data: Data(copied.absoluteString.utf8))],
        ])

        await reclaim(under: parent, clipboard: clipboard)

        #expect(clipboard.dataByItem == [[.fileURL: Data(copied.absoluteString.utf8)]])
        #expect([landed, copied].map(clipboard.sandbox.grants(of:)) == [0, 0])
        #expect(clipboard.sandbox.unheldGiveBacks.isEmpty)
    }
}
