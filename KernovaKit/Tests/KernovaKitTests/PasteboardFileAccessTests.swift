import AppKit
import Foundation
import KernovaClipboardItems
import KernovaTestSupport
import Testing

@testable import KernovaPasteboard

/// The grants reading a pasteboard's file URLs takes and the bookmarks a copy's read makes, held by what the read
/// offers, over a fake pasteboard whose sandbox counts grants and follows bookmarks as a Mac does.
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

    /// What a drop of `pasteboard` offers.
    private func dropOutcome(_ pasteboard: FakePasteboard) async -> ClipboardOfferComposer.Outcome {
        ClipboardOfferComposer.drop(
            of: await ClipboardPasteboardReader.readDrop(from: pasteboard, promises: [], sizeOf: nil),
            vocabulary: PasteboardTypeVocabulary())
    }

    /// The offer reading `pasteboard` makes as `drop` or as a copy says, or nil, recorded, when it makes none.
    private func offer(_ pasteboard: FakePasteboard, drop: Bool) async -> ClipboardLocalOffer? {
        let outcome: ClipboardOfferComposer.Outcome
        if drop {
            outcome = await dropOutcome(pasteboard)
        } else {
            guard
                case .holds(let holding) = await ClipboardPasteboardReader.readCopy(
                    from: pasteboard, publisher: .elsewhere(), sizeOf: nil
                ).reading
            else {
                Issue.record("expected the copy read, got this side's own publication")
                return nil
            }
            outcome = ClipboardOfferComposer.copy(of: holding, vocabulary: PasteboardTypeVocabulary())
        }
        guard case .offer(let source, let lost) = outcome, lost.isEmpty else {
            Issue.record("expected an offer leaving nothing out, got \(outcome)")
            return nil
        }
        return source
    }

    private struct NotAFile: Error {
        let served: ClipboardServedRepresentation
    }

    /// The FILE `source` serves of its first item, which the caller holds its grant while it has.
    private func servedFile(of source: ClipboardLocalOffer?) async throws -> (url: URL, served: ClipboardServed) {
        let served = try await #require(source).serve(item: 0, representation: 0, byteCeiling: .max)
        guard case .file(let url) = served.representation else { throw NotAFile(served: served.representation) }
        return (url, served)
    }

    @Test("A copy's offer holds no grant while it stands: its read gives each back once it has bookmarked the file")
    func copyOfferHoldsNoGrant() async throws {
        let files = [try file("a.txt"), try file("b.txt")]
        let pasteboard = FakePasteboard()
        pasteboard.setFiles(files)
        let sandbox = pasteboard.sandbox

        let source = await offer(pasteboard, drop: false)

        withExtendedLifetime(source) {
            #expect(source?.items.count == 2)
            #expect(files.map(sandbox.grants(of:)) == [0, 0])
        }
        #expect(sandbox.bookmarksAsked == 2)
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }

    @Test("A drop of files none of which this process can open gives their grants back as the read ends")
    func unopenableDropGivesBackAtOnce() async throws {
        let locked = try file("locked.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        let pasteboard = FakePasteboard()
        pasteboard.setFiles([locked])

        let outcome = await dropOutcome(pasteboard)

        guard case .nothingOfferable(let lost) = outcome, lost.count == 1 else {
            Issue.record("expected nothing offerable, one item left out, got \(outcome)")
            return
        }
        let sandbox = pasteboard.sandbox
        try await sandbox.changed.wait { sandbox.grants(of: locked) == 0 }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }

    @Test("A copied file that refuses a bookmark is offered from its path, under its grant, held until the offer goes")
    func unbookmarkableCopiedFileIsHeldByItsOffer() async throws {
        let files = [try file("refusing.txt"), try file("b.txt")]
        let pasteboard = FakePasteboard()
        pasteboard.setFiles(files)
        let sandbox = pasteboard.sandbox
        sandbox.refuseBookmarks(of: files[0])

        var source = await offer(pasteboard, drop: false)
        #expect(source?.items.count == 2)
        #expect(files.map(sandbox.grants(of:)) == [1, 0])
        #expect(sandbox.logged.count == 1)
        #expect(sandbox.logged.first?.contains("item 0") == true)
        let pulled = try await servedFile(of: source)
        #expect(pulled.url.resolvingSymlinksInPath().path == files[0].resolvingSymlinksInPath().path)
        #expect(pulled.served.access == nil)
        source = nil

        try await sandbox.changed.wait { sandbox.grants(of: files[0]) == 0 }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }

    @Test("Two ends reading one copy each serve its file, the second through the bookmark the first made")
    func twoReadsOfOneCopyBothServe() async throws {
        let copied = try file("copied.txt")
        let pasteboard = FakePasteboard()
        pasteboard.setFiles([copied])
        let sandbox = pasteboard.sandbox

        let first = await offer(pasteboard, drop: false)
        let second = await offer(pasteboard, drop: false)
        let pulls = [try await servedFile(of: first), try await servedFile(of: second)]

        let path = copied.resolvingSymlinksInPath().path
        #expect(pulls.map { $0.url.resolvingSymlinksInPath().path } == [path, path])
        #expect(sandbox.grants(of: copied) == 2)
        #expect(sandbox.bookmarksAsked == 1)
    }

    @Test("Two reads of one copy, the second while the first bookmarks, bookmark each file once and hold nothing")
    func readsOfOneCopyBookmarkEachFileOnce() async throws {
        let files = [try file("a.txt"), try file("b.txt")]
        let pasteboard = FakePasteboard()
        pasteboard.setFiles(files)
        let sandbox = pasteboard.sandbox

        // Both reads wait on the main actor before either runs, so the second reads while the first bookmarks.
        let first = Task { await offer(pasteboard, drop: false) }
        let second = Task { await offer(pasteboard, drop: false) }
        let sources = [await first.value, await second.value]

        #expect(sandbox.bookmarksAsked == files.count)
        #expect(sandbox.logged.isEmpty)
        #expect(sources.map { ($0?.source as? PasteboardHolding)?.fileAccess == nil } == [true, true])
        #expect(files.map(sandbox.grants(of:)) == [0, 0])
        let path = files[0].resolvingSymlinksInPath().path
        for source in sources {
            #expect(try await servedFile(of: source).url.resolvingSymlinksInPath().path == path)
        }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }
}
