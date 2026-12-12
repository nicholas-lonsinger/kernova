#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaContainer
import KernovaFileTree
import KernovaItemTransfer
import KernovaLogging
import KernovaPortableTestSupport
import KernovaStaging
import KernovaSynchronization
import KernovaWire
import Testing

@testable import KernovaClipboardItems

/// A held FILE pull of the far side's offer, landed by this side's own item sink and charged to the offer's budget,
/// through every order its holds can let go of it in and every way an attempt can end.
@Suite("A held pull")
struct ClipboardHeldPullTests {
    /// The paste ceiling, and the file's size: more than half of it.
    private static let ceiling: UInt64 = 10_000
    private static let size = 6_000

    /// When the hold is let go of.
    enum LetGo: CaseIterable, Sendable {
        case cancelledInFlight, releasedInFlight, afterItEnded
    }

    /// How the attempt ends.
    enum Ending: CaseIterable, Sendable {
        case landed, failed
    }

    // Rated S2 + D2: Files' Cancel, or an app reading a little and closing, then the paste or a reopen of a file over
    // half the room fails "Input/output error" in the guest, and the Mac says the file is over a limit it is under,
    // whenever the reread comes before the sink has handled the cancelled attempt's abort.
    @Test("A file pulled again before its cancelled attempt's abort was handled lands, and gives its room back")
    func pulledAgainLands() async throws {
        let scratch = try PortableScratchDirectory(prefix: "ClipboardHeldPullTests")
        let link = SinkLink()
        let offer = Self.offer(link: link, staging: scratch.url)
        let content = Data((0..<Self.size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })

        // The first attempt's sink admits the root, charging all of it, and its reader lets go.
        let first = offer.pullFile(item: 0, representation: 0, arrival: nil) { _ in
            Issue.record("a hold heard the end of an attempt it let go of")
        }
        let (id1, order1) = try await link.order(1)
        #expect(
            try await link.sink(.begin(id1, order1, Self.representation), .bytes(id1, Self.container(content))) == nil)
        #expect(offer.pasteRoom.bytes == Self.ceiling - UInt64(Self.size))
        first.cancel()
        #expect(link.cancelled.withLock { $0 } == [id1])

        // Read again before the sink handled the first attempt's abort, whose end follows it.
        let heard = Locked<[URL?]>([])
        let second = offer.pullFile(item: 0, representation: 0, arrival: nil) { url in
            heard.withLock { $0.append(url) }
        }
        try await link.abort(id1)
        offer.ended(id1, .closed(.resetLocally(WireError(.cancelled))))

        let (id2, order2) = try await link.order(2)
        let landed = try await link.land(id2, order2, Self.container(content))
        offer.ended(id2, landed)
        guard case .landed = landed else {
            Issue.record("the second attempt ended \(landed), not landed")
            return
        }
        let url = try #require(heard.withLock { $0 }.first.flatMap { $0 })
        #expect(try Data(contentsOf: url) == content)

        // Let go of, what it landed goes, and the next attempt has the whole room again.
        second.release()
        let third = offer.pullFile(item: 0, representation: 0, arrival: nil) { _ in }
        defer { third.cancel() }
        let (_, order3) = try await link.order(3)
        #expect(order3.request.byteCeiling == Self.ceiling)
        #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.path) is still in staging")
    }

    // Rated S1 + D3: a pasted file's landed copy stays on the guest's disk after its paste was cancelled or the Mac's
    // clipboard moved on, until three later offers' landings evict its offer's staging generation.
    @Test(
        "What an attempt landed goes once every hold let go of it and it ended, in either order",
        arguments: LetGo.allCases, Ending.allCases)
    func landingGoes(_ letGo: LetGo, _ ending: Ending) async throws {
        let scratch = try PortableScratchDirectory(prefix: "ClipboardHeldPullTests")
        let link = SinkLink()
        let offer = Self.offer(link: link, staging: scratch.url)
        let content = Data(repeating: 9, count: 100)
        let heard = Locked<[URL?]>([])
        let hold = offer.pullFile(item: 0, representation: 0, arrival: nil) { url in heard.withLock { $0.append(url) } }
        let (id, order) = try await link.order(1)

        if letGo != .afterItEnded {
            letGo == .cancelledInFlight ? hold.cancel() : hold.release()
            #expect(link.cancelled.withLock { $0 } == (letGo == .cancelledInFlight ? [id] : []))
        }
        let result: ItemPullResult
        switch ending {
        case .landed: result = try await link.land(id, order, Self.container(content))
        case .failed:
            try await link.abort(id)
            result = .failed(WireError(.readFailed))
        }
        offer.ended(id, result)
        let directory = try #require(link.directory(of: order))
        if letGo == .afterItEnded {
            let landedAt = ending == .landed ? directory.appendingPathComponent("a") : nil
            #expect(heard.withLock { $0 } == [landedAt])
            hold.release()
        } else {
            #expect(heard.withLock { $0 }.isEmpty, "a hold heard the end of an attempt it let go of")
        }
        // The next attempt begins only once what this one landed is gone.
        let next = offer.pullFile(item: 0, representation: 0, arrival: nil) { _ in }
        defer { next.cancel() }
        _ = try await link.order(2)
        #expect(!FileManager.default.fileExists(atPath: directory.path), "\(directory.path) is still in staging")
    }

    // MARK: - Support

    private static var representation: Representation {
        var representation = Representation()
        representation.storage = .file
        representation.name = Data("a".utf8)
        representation.sizeEstimate = UInt64(size)
        return representation
    }

    /// An offer of one item, a FILE named `a`, pulled over `link` into staging under `staging`.
    private static func offer(link: SinkLink, staging: URL) -> ClipboardRemoteOffer {
        var item = OfferedItem()
        item.representations = [representation]
        let root = ProcessStagingRoot(parent: staging.appendingPathComponent("staging", isDirectory: true))
        return ClipboardRemoteOffer(
            header: ItemSetHeaderValue(
                feature: .clipboard, token: Data(repeating: 7, count: 16), concealed: false, count: 1),
            items: [item], link: link, staging: ClipboardFileStaging(label: "test", root: root), generation: 0,
            ceiling: { ceiling }, registry: ClipboardPullRegistry(),
            logger: KernovaLogger(subsystem: "app.kernova", category: "test"), readouts: nil, landed: {},
            cancelled: { _ in })
    }

    /// A FILE container of `content`.
    private static func container(_ content: Data) throws -> Data {
        var header = EntryHeader()
        header.type = .file
        header.mode = 0o644
        header.plain.size = UInt64(content.count)
        var encoder = ContainerEncoder(
            accepting: ContainerAcceptance(storage: .file, byteCeiling: .max, decmpfsTypes: [], acceptsLZ4: false),
            policy: .never)
        return try encoder.entry(header) + encoder.bytes(content) + encoder.end()
    }
}

/// A link whose pulls this side's own item sink lands, each as the test drives it: it opens every pull at once,
/// recording its order, and records each cancel.
private final class SinkLink: ClipboardItemLink {
    let cancelled = Locked<[ItemPullID]>([])
    private let orders = Locked<[(ItemPullID, ItemPullOrder)]>([])
    private let ordered = AsyncGate()
    private let sinkAdapter = ItemSinkAdapter(fileSystem: POSIXTreeFileSystem(), decodingWorkers: 0)
    private let reports: AsyncStream<ItemSinkInput>
    private let reporter: ItemSinkReporter

    init() {
        let (stream, continuation) = AsyncStream<ItemSinkInput>.makeStream()
        reports = stream
        reporter = ItemSinkReporter(ItemConnection(role: .sessionPeer)) { continuation.yield($0) }
    }

    /// The `count`th pull opened, once it is.
    func order(_ count: Int, fileID: String = #fileID, line: Int = #line) async throws -> (ItemPullID, ItemPullOrder) {
        try await ordered.wait(named: "pull #\(count) to open", fileID: fileID, line: line) {
            orders.withLock { $0.count >= count }
        }
        return orders.withLock { $0[count - 1] }
    }

    /// The directory `order` lands in.
    func directory(of order: ItemPullOrder) -> URL? {
        guard case .staged(let directory, _) = order.landing else { return nil }
        return URL(fileURLWithPath: directory, isDirectory: true)
    }

    /// Hands the sink `effects`, one at a time, each once the sink reported on the one before: the sink's refusal,
    /// or nil.
    func sink(_ effects: ItemSinkEffect...) async throws -> WireError? {
        for effect in effects {
            sinkAdapter.handle(effect, reporter: reporter)
            guard case .bytes = effect else { continue }
            if case .refused(_, let error) = try await next() { return error }
        }
        return nil
    }

    /// Lands `container` as pull `id` of `order`: its end, as the core reports it.
    func land(_ id: ItemPullID, _ order: ItemPullOrder, _ container: Data) async throws -> ItemPullResult {
        var representation = Representation()
        representation.storage = .file
        if let error = try await sink(.begin(id, order, representation), .bytes(id, container)) {
            try await abort(id)
            return .failed(error)
        }
        sinkAdapter.handle(.finish(id), reporter: reporter)
        while true {
            switch try await next() {
            case .verified: sinkAdapter.handle(.commit(id), reporter: reporter)
            case .published(_, let item): return .landed(item)
            case .refused(_, let error), .publishFailed(_, let error):
                try await abort(id)
                return .failed(error)
            case .consumed, .aborted: continue
            }
        }
    }

    /// The sink handles pull `id`'s abort, removing what it landed.
    func abort(_ id: ItemPullID) async throws {
        sinkAdapter.handle(.abort(id), reporter: reporter)
        while case let report = try await next(), report != .aborted(id) {}
    }

    private func next(fileID: String = #fileID, line: Int = #line) async throws -> ItemSinkInput {
        let reports = reports
        return try await Backstop("the sink's next report", fileID: fileID, line: line).run {
            var iterator = reports.makeAsyncIterator()
            guard let report = await iterator.next() else { throw TestFailure("the sink's reports ended") }
            return report
        }
    }

    func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {}
    func withdrawOffer(_ token: Data, code: ErrorCode) {}
    func releaseOffer(_ token: Data) {}
    func refuseOffer(_ token: Data, _ error: WireError) {}
    func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {}

    func pullItem(_ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void) {
        let id = orders.withLock { orders in
            let id = ItemPullID(
                generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: UInt32(orders.count) * 2 + 2))
            orders.append((id, order))
            return id
        }
        completion(.success(id))
        ordered.notify()
    }

    func cancelPull(_ id: ItemPullID) {
        cancelled.withLock { $0.append(id) }
    }

    func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        account: ByteBudget.Account?
    ) throws(WireError) -> ItemPullOrder {
        try sinkAdapter.order(
            token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
            account: account)
    }
}
#endif
