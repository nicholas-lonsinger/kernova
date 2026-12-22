#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaPortableTestSupport
import KernovaWire
import Testing

@testable import KernovaX11Clipboard

/// ``X11DragOut`` over a selection whose every read the test answers: a taken drag is handed over only once the
/// guest's drag is observed over, a take of one already over is refused, and an ended offer serves nothing.
@Suite("X11 drag out")
@MainActor
struct X11DragOutTests {
    /// The selection, each read of its file list waiting for the test's answer.
    @MainActor
    final class FakeSelection: X11DragSelection {
        private(set) var generation = ClipboardGeneration(0)
        private var replacements = 0
        private var changed: (@MainActor () -> Void)?
        private var reads: [CheckedContinuation<X11FileListReading, Never>] = []
        private let asked = AsyncGate()

        private final class Observation: ClipboardObservation {}

        func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
            self.changed = changed
            return Observation()
        }

        func readFileList() async -> X11FileListReading {
            await withCheckedContinuation { continuation in
                reads.append(continuation)
                asked.notify()
            }
        }

        /// Another drag replaces the selection.
        func replace() {
            replacements += 1
            generation = ClipboardGeneration(replacements)
            changed?()
        }

        /// Waits until a read is waiting for its answer.
        func awaitRead() async throws {
            try await asked.wait(named: "a read of the file list") { !reads.isEmpty }
        }

        /// Answers the oldest read waiting.
        func answer(_ reading: X11FileListReading) async throws {
            try await awaitRead()
            reads.removeFirst().resume(returning: reading)
        }
    }

    @MainActor
    final class FakePeer: X11DragPeer {
        private(set) var offers: [Data] = []
        private(set) var withdrawn: [Data] = []
        private(set) var answers: [DragTakeAnswer] = []
        private let changed = AsyncGate()

        func offerDrag(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
            offers.append(offer.token)
            changed.notify()
        }

        func withdrawDrag(_ token: Data) {
            withdrawn.append(token)
        }

        func answerTake(_ id: DragTakeID, _ answer: DragTakeAnswer) {
            answers.append(answer)
            changed.notify()
        }

        func wait(forOffers count: Int) async throws {
            try await changed.wait(named: "offer \(count)") { offers.count >= count }
        }

        func wait(forAnswers count: Int) async throws {
            try await changed.wait(named: "answer \(count)") { answers.count >= count }
        }
    }

    private static let take = DragTakeID(
        generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: 2))
    private static let cancelled = DragTakeAnswer.report(.cancelled)

    private let selection = FakeSelection()
    private let peer = FakePeer()
    private let scratch: PortableScratchDirectory
    private let out: X11DragOut
    /// A drag of a file of 5 bytes, a link, a folder holding one of 3, and a file with no path.
    private let entries: [X11FileList.Entry]

    init() throws {
        scratch = try PortableScratchDirectory(prefix: "kernova-drag")
        let file = scratch.url.appendingPathComponent("a.txt")
        let folder = scratch.url.appendingPathComponent("d", isDirectory: true)
        try Data("hello".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("abc".utf8).write(to: folder.appendingPathComponent("inner"))
        entries = [
            .path(Array(file.path.utf8)), .link("https://example.com/cat.png"), .path(Array(folder.path.utf8)),
            .lost("trash:///gone"),
        ]
        out = X11DragOut(selection: selection, peer: peer, clock: TestEngineClock())
        out.setUsable(true)
    }

    /// A drag starts, and the host takes what is offered for it, leaving the take's own read waiting.
    private func takenDrag() async throws -> Data {
        selection.replace()
        try await selection.answer(.entries(entries))
        try await peer.wait(forOffers: 1)
        let token = try #require(peer.offers.first)
        out.take(Self.take, token: token)
        return token
    }

    private func content(_ token: Data, item: UInt32) -> Result<ItemContent, WireError> {
        var request = PullRequest()
        request.token = token
        request.item = item
        return out.content(request)
    }

    /// What proves a drag over.
    enum Proof: CaseIterable {
        case refused, movedOn, replaced
    }

    @Test(
        "the drag is reported cancelled only once its list is refused or the selection moved on, never on a read unanswered",
        arguments: Proof.allCases)
    func cancelledOnlyOnceOver(_ proof: Proof) async throws {
        _ = try await takenDrag()
        try await selection.answer(.entries(entries))
        try await peer.wait(forAnswers: 2)
        guard case .report(.listed(let listed)) = peer.answers[0] else {
            Issue.record("no listing: \(peer.answers)")
            return
        }
        let representations = listed.compactMap(\.representations.first)
        #expect(representations.map { String(decoding: $0.name, as: UTF8.self) } == ["a.txt", "d", "gone"])
        #expect(representations.map(\.storage) == [.file, .folder, .file])
        #expect(representations.map(\.sizeEstimate) == [5, 0, 0])
        #expect(peer.answers[1] == .report(.awaitingCancel))

        for reading in [X11FileListReading.entries(entries), .unanswered, .unanswered] {
            try await selection.answer(reading)
            try await selection.awaitRead()
            #expect(peer.answers.count == 2, "answered on \(reading): \(peer.answers)")
        }

        switch proof {
        case .refused: try await selection.answer(.refused)
        case .movedOn: try await selection.answer(.movedOn)
        case .replaced:
            selection.replace()
            try await selection.answer(.unanswered)
        }
        try await peer.wait(forAnswers: 5)
        // The drag that replaced it has a read of its own waiting.
        if proof == .replaced { try await selection.answer(.noFileList) }
        #expect(
            Array(peer.answers.dropFirst(2)) == [Self.cancelled, .report(.named([])), .caught(sizes: [5, 3, 0])])
    }

    /// What the take's read of a drag that is over finds.
    enum Over: CaseIterable {
        case refused, unanswered, otherFiles, replaced
    }

    @Test("a take of a drag that is over is refused DRAG_NOT_CURRENT", arguments: Over.allCases)
    func takeOfADragThatIsOver(_ over: Over) async throws {
        let token = try await takenDrag()
        try await selection.awaitRead()
        switch over {
        case .refused: try await selection.answer(.refused)
        case .unanswered: try await selection.answer(.unanswered)
        case .otherFiles: try await selection.answer(.entries(Array(entries.prefix(1))))
        case .replaced:
            selection.replace()
            try await selection.answer(.entries(entries))
        }
        try await peer.wait(forAnswers: 1)
        if over == .replaced { try await selection.answer(.noFileList) }
        #expect(peer.answers == [.refused(WireError(.dragNotCurrent))])
        #expect(content(token, item: 0) == .failure(Self.unserved))
    }

    private static let unserved = WireError(
        .itemRepresentationUnavailable, debugDetail: "no such dragged item is served")

    @Test("an offer that ended serves nothing more, and its take says nothing more")
    func endedOfferServesNothing() async throws {
        let token = try await takenDrag()
        try await selection.answer(.entries(entries))
        try await peer.wait(forAnswers: 2)
        guard case .success(.tree(let path)) = content(token, item: 0) else {
            Issue.record("the file is not served")
            return
        }
        #expect(FileManager.default.contents(atPath: path) == Data("hello".utf8))
        try await selection.awaitRead()

        out.offerEnded(token)
        #expect(content(token, item: 0) == .failure(Self.unserved))
        // The read under way answers as the guest's drag ends.
        try await selection.answer(.refused)
        // The next drag's offer follows that read's resumption on the main actor.
        selection.replace()
        try await selection.answer(.entries(entries))
        try await peer.wait(forOffers: 2)
        #expect(peer.answers.count == 2, "\(peer.answers)")
    }
}
#endif
