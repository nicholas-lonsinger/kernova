import AppKit
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaKit
import KernovaTestSupport
import KernovaWire
import Testing

/// One side's clipboard end: what the host takes of the guest's offers under its gate, the host's request for the
/// guest's clipboard, and the passthrough poll and publish behaviors, each over a fake pasteboard and an in-memory
/// connection the test steps.
@Suite("ClipboardEnd", .caseScoped)
@MainActor
struct ClipboardEndTests {
    private typealias Pair = ClipboardEndPair<PasteboardPairedClipboard>

    private let staging = TestStagingRoot()
    private let scratch = TestScratchDirectory(prefix: "clipboard-end")

    init() throws {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
    }

    private func readOutcomes(_ pair: Pair, _ side: ClipboardWire.Side) -> [ClipboardReadOutcome] {
        (pair.events[side] ?? []).compactMap { if case .readEnded(_, let outcome) = $0 { outcome } else { nil } }
    }

    // MARK: - File grants

    /// A host end whose copy of `copied` the guest's end holds open, and that offer.
    private func openCopy(_ copied: URL, gate: ClipboardOfferGate) async throws -> (Pair, ItemOffer) {
        try Data("copied".utf8).write(to: copied)
        let pair = Pair(staging: staging.root, gate: gate)
        try await pair.settle()
        pair.clipboard(.host).pasteboard.setFiles([copied])
        if gate == .everyCopy { pair.poll() } else { pair.host.offerOnCommand() }
        try await pair.settle()
        return (pair, try #require(pair.wire?.opened(.host).last))
    }

    /// A pull of `offer`'s first item's first representation, as stream `stream` carries it.
    private static func pull(of offer: ItemOffer, stream: UInt32 = 1) -> (ItemPullID, PullRequest) {
        var request = PullRequest()
        request.token = offer.token
        return (ItemPullID(generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: stream)), request)
    }

    /// The path `content` serves its tree or item from, its links resolved.
    private static func treePath(_ content: Result<ItemContent, WireError>) -> String? {
        let path: String
        switch content {
        case .success(.tree(let tree)), .success(.item(let tree, _)): path = tree
        default: return nil
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    @Test("A copy of files is offered reading none of its types' bytes and taking no grant of its files")
    func copyReadsNothingOfItsFiles() async throws {
        let photo = scratch.url.appendingPathComponent("photo.jpeg")
        let document = scratch.url.appendingPathComponent("document.txt")
        try Data("jpeg".utf8).write(to: photo)
        try Data("text".utf8).write(to: document)
        let pair = Pair(staging: staging.root, gate: .everyCopy)
        try await pair.settle()
        let pasteboard = pair.clipboard(.host).pasteboard
        // A Photos copy, its file URL beside the image's own bytes, and a Finder copy, beside the file's name.
        pasteboard.setItems([
            [
                (type: .fileURL, data: Data(photo.absoluteString.utf8)),
                (type: NSPasteboard.PasteboardType("public.jpeg"), data: Data("jpeg".utf8)),
            ],
            [(type: .fileURL, data: Data(document.absoluteString.utf8)), (type: .string, data: Data("text".utf8))],
        ])
        pair.poll()
        try await pair.settle()

        #expect(pair.wire?.opened(.host).last?.items.count == 2)
        #expect(pasteboard.reads.isEmpty)
        #expect([photo, document].map(pasteboard.sandbox.grants(of:)) == [0, 0])
    }

    /// What comes before a pull's serve of a copied file ends.
    enum ServeEnding: CaseIterable, Sendable {
        /// Nothing.
        case served
        /// Its offer ending.
        case offerEndedFirst
        /// The connection leaving.
        case linkDownFirst
        /// A new copy replacing the one it serves.
        case copyReplacedFirst
    }

    @Test(
        "A pull of a copied file takes its grant, held while the copy stands and while a serve of it runs",
        arguments: ServeEnding.allCases)
    func pullHoldsItsGrantWhileItsCopyStandsAndItsServeRuns(ending: ServeEnding) async throws {
        let copied = scratch.url.appendingPathComponent("copied.txt")
        let (pair, offer) = try await openCopy(copied, gate: .everyCopy)
        let pasteboard = pair.clipboard(.host).pasteboard
        let sandbox = pasteboard.sandbox
        let link = try #require(pair.wire).hostLink
        let (id, request) = Self.pull(of: offer)
        let host = pair.host
        #expect(sandbox.grants(of: copied) == 0)

        let served = try await offCooperativePool { host.content(id, request) }
        #expect(Self.treePath(served) == copied.resolvingSymlinksInPath().path)
        #expect(sandbox.grants(of: copied) == 1)
        let replace = {
            pasteboard.setString("next", forType: .string)
            pair.poll()
            try await pair.settle()
        }
        switch ending {
        case .served:
            break
        case .offerEndedFirst:
            host.deliver(
                .offerEnded(.clipboard, .local, token: offer.token, .resetLocally(WireError(.cancelled))), on: link)
            try await drainMainQueue()
        case .linkDownFirst:
            pair.linkDown()
            try await pair.settle()
        case .copyReplacedFirst:
            try await replace()
        }
        #expect(sandbox.grants(of: copied) == 1)

        host.deliver(.serveEnded(.clipboard, id, PullRequest(), .landed), on: link)
        try await drainMainQueue()
        if ending != .copyReplacedFirst {
            #expect(sandbox.grants(of: copied) == 1)
            try await replace()
        }

        try await sandbox.changed.wait { sandbox.grants(of: copied) == 0 }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }

    @Test("A pull that ends before its content is asked for takes no grant")
    func pullEndedFirstTakesNoGrant() async throws {
        let copied = scratch.url.appendingPathComponent("copied.txt")
        let (pair, offer) = try await openCopy(copied, gate: .everyCopy)
        let (id, request) = Self.pull(of: offer)
        let host = pair.host
        host.deliver(
            .serveEnded(.clipboard, id, PullRequest(), .closed(.connectionLost)), on: try #require(pair.wire).hostLink)
        try await drainMainQueue()

        let served = try await offCooperativePool { host.content(id, request) }

        guard case .failure(let error) = served else {
            Issue.record("served \(served)")
            return
        }
        #expect(error.code == .cancelled)
        #expect(pair.clipboard(.host).pasteboard.sandbox.grants(of: copied) == 0)
    }

    /// When a pull's serve ends, against its content's answer.
    enum ServeEnd: CaseIterable, Sendable {
        case afterItsAnswer
        case beforeItsAnswer
    }

    @Test("A serve's end gives its grant back while something else still refers to it", arguments: ServeEnd.allCases)
    func serveEndGivesItsGrantBackWhateverRefersToIt(end: ServeEnd) async throws {
        let sandbox = FakeSandbox()
        let file = scratch.url.appendingPathComponent("served.txt")
        let grant = try #require(sandbox.fileGrants.startAccessing(file))
        let waits = ClipboardServeWaits()
        let id = ItemPullID(generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: 1))
        let ended = ItemTransferEvent.serveEnded(.clipboard, id, PullRequest(), .landed)

        _ = try await offCooperativePool {
            waits.content(id, token: Data()) {
                if end == .beforeItsAnswer { waits.end(by: ended) }
                return .init(.success(.tree(path: file.path)), access: grant)
            }
        }
        if end == .afterItsAnswer { waits.end(by: ended) }

        withExtendedLifetime(grant) {
            #expect(sandbox.grants(of: file) == 0)
        }
        #expect(sandbox.unheldGiveBacks.isEmpty)
    }

    // MARK: - The poll

    /// Where the poll first looks at a copy reaching the pasteboard in stages.
    enum FirstLook: CaseIterable, Sendable {
        /// The copy has taken the pasteboard and declared nothing.
        case beforeItsType
        /// The copy has declared its type and written none of its bytes.
        case beforeItsBytes
    }

    @Test(
        "A copy that takes the pasteboard, declares its type, then writes its bytes is offered and stays offered: a pull before the bytes fails, one after gets them",
        arguments: FirstLook.allCases)
    func copyInStagesIsOfferedAndServed(firstLook: FirstLook) async throws {
        let pair = Pair(staging: staging.root, gate: .everyCopy)
        try await pair.settle()
        let pasteboard = pair.clipboard(.host).pasteboard
        let type = PasteboardPairedClipboard.type(naming: "h1")

        pasteboard.takeFromAnotherProcess()
        if firstLook == .beforeItsType {
            pair.poll()
            try await pair.settle()
        }
        pasteboard.declareFromAnotherProcess([type])
        pair.poll()
        try await pair.settle()
        let offer = try #require(pair.wire?.opened(.host).last)
        #expect(Pair.name(of: offer.items) == "h1")
        let host = pair.host

        let (early, earlyRequest) = Self.pull(of: offer)
        let unwritten = try await offCooperativePool { host.content(early, earlyRequest) }
        guard case .failure(let error) = unwritten else {
            Issue.record("a pull before the copy wrote its bytes was served \(unwritten)")
            return
        }
        #expect(error.code == .readFailed)

        pasteboard.writeDeclared([type: Data("h1".utf8)])
        pair.poll()
        try await pair.settle()
        let (late, lateRequest) = Self.pull(of: offer, stream: 3)
        let written = try await offCooperativePool { host.content(late, lateRequest) }
        #expect(written == .success(.inline(Data("h1".utf8))))
    }

    @Test("A type a copy adds to its item after a poll read it is offered too")
    func typeAddedToACopyIsOffered() async throws {
        let pair = Pair(staging: staging.root, gate: .everyCopy)
        try await pair.settle()
        let pasteboard = pair.clipboard(.host).pasteboard

        pasteboard.takeFromAnotherProcess()
        pasteboard.declareFromAnotherProcess([PasteboardPairedClipboard.type(naming: "h1")])
        pair.poll()
        try await pair.settle()
        pasteboard.declareFromAnotherProcess([PasteboardPairedClipboard.type(naming: "h2")])
        pair.poll()
        try await pair.settle()

        let offer = try #require(pair.wire?.opened(.host).last)
        #expect(Pair.name(of: offer.items) == "h1+h2")
    }
}
