import AppKit
import Foundation
import KernovaClipboardItems
import KernovaTestSupport
import Testing

@testable import KernovaPasteboard

/// The grants reading a drop's file URLs takes, held by what the read offers, over a fake pasteboard whose sandbox
/// counts grants as a Mac does.
@Suite("PasteboardFileAccess", .caseScoped)
@MainActor
struct PasteboardFileAccessTests {
    private let scratch = TestScratchDirectory(prefix: "pasteboard-file-access")

    init() throws {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
    }

    private func file(_ name: String) throws -> URL {
        let url = scratch.url.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    /// What a drop of `pasteboard` offers, and the names of the files it left out.
    private func dropOutcome(_ pasteboard: FakePasteboard) async -> (ClipboardOfferComposer.Outcome, [String]) {
        let read = await ClipboardPasteboardReader.readDrop(from: pasteboard, promises: [], sizeOf: nil)
        return (ClipboardOfferComposer.drop(of: read.holding, vocabulary: PasteboardTypeVocabulary()), read.lost)
    }

    @Test("A drop of files none of which this process can open gives their grants back as the read ends")
    func unopenableDropGivesBackAtOnce() async throws {
        let locked = try file("locked.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        let pasteboard = FakePasteboard()
        pasteboard.setFiles([locked])

        let (outcome, lost) = await dropOutcome(pasteboard)

        guard case .nothingOfferable = outcome, lost.count == 1 else {
            Issue.record("expected nothing offerable, one item left out, got \(outcome), \(lost)")
            return
        }
        let sandbox = pasteboard.sandbox
        try await sandbox.changed.wait { sandbox.grants(of: locked) == 0 }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }
}
