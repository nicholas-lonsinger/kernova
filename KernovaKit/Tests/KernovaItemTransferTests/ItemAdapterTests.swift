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
import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaFileTree
import KernovaItemTransfer
import KernovaLogging
import KernovaPortableTestSupport
import KernovaSynchronization
import KernovaTreeTransfer
import KernovaWire
import Testing

/// The item adapters moving a representation from a source to a sink, effect by effect, as the core drives them.
@Suite("Item adapters")
struct ItemAdapterTests {
    @Test("a termination discard after the pull's own abort still removes the landing before it returns")
    func discardAfterAbortRemoves() async throws {
        let bench = try Bench()
        let (sinks, sinkReporter) = Inbox<ItemSinkInput>.make { ItemSinkReporter(ItemConnection(role: .host), $0) }
        let (sink, more) = try await bench.pullMidCopy(reporter: sinkReporter, reports: sinks, more: 24)
        // Queue more writes on the pull's lane, unawaited, as a pull mid-copy has.
        for bytes in more { sink.handle(.bytes(Bench.id, bytes), reporter: sinkReporter) }
        // The hub queue's abort for the termination's own cancel lands first.
        sink.handle(.abort(Bench.id), reporter: sinkReporter)
        sink.discardForTermination()

        #expect(try bench.names("landed").isEmpty, "discardForTermination returned with a landing still on disk")
    }

    /// How a peer runtime ends for good.
    enum RuntimeEnding: CaseIterable {
        /// Its shell closes it while it holds a connection.
        case close
        /// It stops on its own: here, a guest with no transport to the host.
        case stop
    }

    @Test(
        "a peer runtime that ends for good hands its shell the exit only once its sink's unpublished landing is gone",
        arguments: RuntimeEnding.allCases)
    func runtimeEndDiscardsLandings(ending: RuntimeEnding) async throws {
        let bench = try Bench()
        // The pull is the sink's alone, not the connection's: the connection's end would abort a pull of its own on
        // the pull's lane, racing the exit, so only the runtime's discard removes this landing before the exit.
        let (sinks, sinkReporter) = Inbox<ItemSinkInput>.make { ItemSinkReporter(ItemConnection(role: .host), $0) }
        let (sink, more) = try await bench.pullMidCopy(reporter: sinkReporter, reports: sinks, more: 24)
        for bytes in more { sink.handle(.bytes(Bench.id, bytes), reporter: sinkReporter) }
        let landedAtExit = Locked<[String]?>(nil)
        let exited = AsyncGate()
        let exit: @Sendable () -> Void = {
            landedAtExit.withLock { $0 = try? bench.names("landed") }
            exited.notify()
        }
        let host = SilentHost()
        let runtime = PeerAgentRuntime(
            claim: PeerClaim(role: .sessionPeer), state: PeerSessionState(),
            registry: PeerFeatureRegistry(
                items: ItemAdapters(source: NoItems(), sink: sink, features: [.drop])),
            dialer: ending == .close ? host : NoTransport(), scheduler: SystemScheduler(), logger: Bench.logger,
            handlers: PeerAgentRuntime.Handlers(stop: { _ in exit() }))

        runtime.start()
        if ending == .close {
            // Its first write is on a connection it holds.
            try await host.written.wait { host.hasWritten }
            runtime.close(exit)
        }

        try await exited.wait { landedAtExit.withLock { $0 } != nil }
        #expect(landedAtExit.withLock { $0 } == [], "the runtime ended with a landing still on disk")
    }

    @Test("a pull's abort is answered only once what it landed at its exact path is gone")
    func abortAnsweredAfterRemoval() async throws {
        let bench = try Bench()
        let landing = bench.path("landed/big.bin")
        let gate = DispatchSemaphore(value: 0)
        let holds = Locked(false)
        let landedAtAnswer = Locked<Bool?>(nil)
        let (sinks, sinkReporter) = Inbox<ItemSinkInput>.make { deliver in
            ItemSinkReporter(ItemConnection(role: .host)) { input in
                if case .aborted = input {
                    landedAtAnswer.withLock { $0 = FileManager.default.fileExists(atPath: landing) }
                }
                // Read before delivering: the test arms the hold only once it has taken the previous report, so a
                // lane descheduled after delivering that report cannot see the hold meant for the next one.
                let held = holds.withLock { $0 }
                deliver(input)
                // Holds the pull's lane where it reports bytes consumed, until the gate opens.
                if case .consumed = input, held { gate.wait() }
            }
        }
        let (sink, more) = try await bench.pullMidCopy(reporter: sinkReporter, reports: sinks, more: 1)
        holds.withLock { $0 = true }
        sink.handle(.bytes(Bench.id, try #require(more.first)), reporter: sinkReporter)
        // The lane reported them and waits at the gate, the landing still in place.
        let consumed = try await sinks.next()
        guard case .consumed? = consumed else {
            Issue.record("the sink reported \(String(describing: consumed)) for the pull's bytes")
            return
        }

        sink.handle(.abort(Bench.id), reporter: sinkReporter)
        holds.withLock { $0 = false }
        gate.signal()

        let answer = try await sinks.next()
        #expect(answer == .aborted(Bench.id))
        #expect(landedAtAnswer.withLock { $0 } == false, "the abort was answered with its landing still on disk")
    }

    @Test("a pull begun after a termination discard opens nothing")
    func beginAfterDiscardOpensNothing() throws {
        let bench = try Bench()
        let sink = ItemSinkAdapter(fileSystem: POSIXTreeFileSystem(), decodingWorkers: 0)
        let reports = Locked<[ItemSinkInput]>([])
        let reporter = ItemSinkReporter(ItemConnection(role: .host)) { report in
            reports.withLock { $0.append(report) }
        }
        var representation = Representation()
        representation.storage = .file
        // A directory that does not exist: a pull that begins reports it refused.
        let order = ItemPullOrder(
            PullRequest(), landing: .staged(directory: bench.path("missing"), name: .exactly(Data("item".utf8))))
        sink.discardForTermination()

        sink.handle(.begin(Bench.id, order, representation), reporter: reporter)
        // Waits on every lane there is, so a lane the begin opened has run.
        sink.discardForTermination()

        #expect(reports.withLock { $0 }.isEmpty)
    }

    @Test("a tree that cannot be read is logged as an error naming its entry, whether it fails opening or midway")
    func readFailureLogged() async throws {
        let bench = try Bench()
        try bench.makeDirectory("source/Folder")
        try #require(mkfifo(bench.path("source/Folder/pipe"), 0o644) == 0)
        typealias Case = (
            content: String, storage: Representation.Storage, path: String, reason: TreeReadFailure.Reason
        )
        let cases: [Case] = [
            ("missing/x", .file, "x", .system(TreeFileSystemError(code: ENOENT))),
            ("source/Folder", .folder, "Folder/pipe", .notCarried(.type(.fifo))),
        ]
        for (content, storage, path, reason) in cases {
            let records = Locked<[(KernovaLogLevel, [LogSegment])]>([])
            let logger = KernovaLogger(
                subsystem: "app.kernova.tests", category: "ItemSource",
                sink: .init {
                    level, _, _, segments in
                    records.withLock { $0.append((level, segments)) }
                })
            let error = try await bench.serveFailure(
                .success(.tree(path: bench.path(content))), storage, on: POSIXTreeFileSystem(), logger: logger)
            #expect(error?.code == .readFailed, "\(content)")
            #expect(error?.debugDetail == reason.description, "\(content)")
            let logged = records.withLock { $0 }
            #expect(logged.count == 1, "\(content)")
            #expect(logged.first?.0 == .error, "\(content)")
            let segments = logged.first?.1 ?? []
            #expect(segments.contains(LogSegment(text: path, isPrivate: true)), "\(content): \(segments)")
            #expect(segments.contains(LogSegment(text: reason.description, isPrivate: false)), "\(content)")
        }
    }

    @Test("an INLINE pull of a file past its byte ceiling is refused TOO_LARGE before any of the file is read")
    func inlineFilePastCeilingRefusedUnread() async throws {
        let bench = try Bench()
        try bench.write(Data(repeating: 7, count: 4_096), to: "source/photo.png")
        let error = try await bench.serveFailure(
            .success(.tree(path: bench.path("source/photo.png"))), .inline, ceiling: 1_000,
            on: InterposedFileSystem(readFailure: EIO))
        #expect(error?.code == .tooLarge)
        #expect(error?.limit == 1_000)
    }

    @Test("an INLINE pull of a file whose name is longer than NAME_MAX delivers the file's bytes")
    func inlineFileWithLongNameDelivered() async throws {
        let bench = try Bench()
        try bench.makeDirectory("source")
        // 765 bytes of UTF-8, which APFS takes as a name.
        let path = bench.path("source/" + String(repeating: "\u{6F22}", count: 255))
        let contents = Data("a picture's bytes".utf8)
        guard FileManager.default.createFile(atPath: path, contents: contents) else {
            try Test.cancel("this file system refuses a name past NAME_MAX")
        }
        #expect(try await bench.inlinePull(of: path) == .inline(contents))
    }

    @Test("an exact path's order asks its volume through the path alone, leaving nothing there or beside it")
    func exactPathOrder() throws {
        let bench = try Bench()
        try bench.makeDirectory("landed")
        let fileSystem = POSIXTreeFileSystem()
        let sink = ItemSinkAdapter(fileSystem: fileSystem)
        let directory = try fileSystem.openDirectory(Array(bench.path("landed").utf8), in: AT_FDCWD)
        defer { fileSystem.close(directory) }

        let order = try sink.order(
            token: Data(count: 16), item: 0, representation: 0, byteCeiling: 9,
            landing: .exactPath(bench.path("landed/x.jpg")))

        #expect(
            order.request.decmpfsTypes
                == (try DecmpfsMatrix.acceptedTypes(landingIn: directory, on: fileSystem)).sorted())
        #expect(try bench.names("landed").isEmpty)
        try bench.write(Data("old".utf8), to: "landed/x.jpg")
        let taken = #expect(throws: WireError.self) {
            try sink.order(
                token: Data(count: 16), item: 0, representation: 0, byteCeiling: 9,
                landing: .exactPath(bench.path("landed/x.jpg")))
        }
        #expect(taken?.posixErrno == EEXIST)
        #expect(try bench.read("landed/x.jpg") == Data("old".utf8))
        #expect(throws: WireError.self) {
            try sink.order(
                token: Data(count: 16), item: 0, representation: 0, byteCeiling: 9, landing: .exactPath("x.jpg"))
        }
    }
}

/// A guest with no transport to the host: every dial fails for good.
struct NoTransport: TransportDialer {
    func dial(_ completion: @escaping @Sendable (Result<any ByteStream, DialFailure>) -> Void) {
        completion(.failure(.permanent))
    }
}

/// A guest's transport to a host that reads what the guest writes and never answers.
final class SilentHost: TransportDialer, ByteStream {
    private struct State: Sendable {
        var queue: DispatchQueue?
        var handler: (@Sendable (ByteStreamEvent) -> Void)?
        var hasWritten = false
        var ended = false
    }

    private let state = Locked(State())
    /// Notified at the guest's first write.
    let written = AsyncGate()

    /// Whether the guest has written.
    var hasWritten: Bool { state.withLock { $0.hasWritten } }

    func dial(_ completion: @escaping @Sendable (Result<any ByteStream, DialFailure>) -> Void) {
        completion(.success(self))
    }

    func start(on queue: DispatchQueue, _ handler: @escaping @Sendable (ByteStreamEvent) -> Void) {
        state.withLock {
            $0.queue = queue
            $0.handler = handler
        }
    }

    func readMore() {}

    func write(_ chunks: [Data], _ completion: @escaping @Sendable (ByteStreamError?) -> Void) {
        let queue = state.withLock { state -> DispatchQueue? in
            state.hasWritten = true
            return state.queue
        }
        written.notify()
        queue?.async { completion(nil) }
    }

    func shutdown() {
        let (queue, handler) = state.withLock { state in
            defer { state.ended = true }
            return state.ended ? (nil, nil) : (state.queue, state.handler)
        }
        guard let queue, let handler else { return }
        queue.async { handler(.ended(.failed(.shutDown))) }
    }
}

/// A source with nothing to serve.
struct NoItems: ItemSource {
    func handle(_ effect: ItemSourceEffect, reporter: ItemSourceReporter) {}
}

/// A scratch directory, and a source and a sink moving one pull through it.
final class Bench: Sendable {
    static let id = ItemPullID(generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: 2))
    /// A logger that records nothing.
    static let logger = KernovaLogger(
        subsystem: "app.kernova.tests", category: "ItemSource", sink: .init { _, _, _, _ in })

    let scratch: PortableScratchDirectory

    init() throws {
        scratch = try PortableScratchDirectory(prefix: "item-adapters")
    }

    func path(_ relative: String) -> String { scratch.path + "/" + relative }

    func makeDirectory(_ relative: String) throws {
        try FileManager.default.createDirectory(atPath: path(relative), withIntermediateDirectories: true)
    }

    func write(_ data: Data, to relative: String) throws {
        let url = URL(fileURLWithPath: path(relative))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func read(_ relative: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path(relative)))
    }

    func names(_ relative: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path(relative)).sorted()
    }

    /// Pulls a 40 MB incompressible file to exactly `landed/big.bin` through a sink reporting to `reporter`, whose
    /// reports `reports` hears: returns the sink once the landing exists under that name, and the next `more`
    /// raw payloads of the pull's container, unsent.
    func pullMidCopy(
        reporter: ItemSinkReporter, reports: Inbox<ItemSinkInput>, more: Int
    ) async throws -> (sink: ItemSinkAdapter<POSIXTreeFileSystem>, more: [Data]) {
        // Incompressible, so the source sends every byte and the lane has them all to write.
        var generator = SplitMix64(seed: 1)
        try write(generator.bytes(40_000_000), to: "source/big.bin")
        try makeDirectory("landed")
        let fileSystem = POSIXTreeFileSystem()
        let content = path("source/big.bin")
        let source = ItemSourceAdapter(fileSystem: fileSystem, sendingCores: 8, logger: Self.logger) { _, _, _, _ in
            .success(.tree(path: content))
        }
        let sink = ItemSinkAdapter(fileSystem: fileSystem, decodingWorkers: 2)
        let order = try sink.order(
            token: Data(count: 16), item: 0, representation: 0, byteCeiling: 1 << 30,
            landing: .exactPath(path("landed/big.bin")))
        var representation = Representation()
        representation.storage = .file
        let (sources, sourceReporter) = Inbox<ItemSourceInput>.make {
            ItemSourceReporter(ItemConnection(role: .sessionPeer), $0)
        }
        source.handle(.serve(Self.id, .clipboard, order.request, representation), reporter: sourceReporter)
        defer { source.handle(.release(Self.id), reporter: sourceReporter) }
        func read() async throws -> Data {
            source.handle(.read(Self.id, maxBytes: WireConstants.maxRawDataPayload), reporter: sourceReporter)
            let read = try await sources.next()
            guard case .bytes(_, let bytes, _)? = read else { throw SourceEnded(read: read) }
            return bytes
        }
        sink.handle(.begin(Self.id, order, representation), reporter: reporter)
        while (try? names("landed"))?.isEmpty ?? true {
            let bytes = try await read()
            sink.handle(.bytes(Self.id, bytes), reporter: reporter)
            let report = try await reports.next()
            guard case .consumed(Self.id, bytes.count, _)? = report else { throw UnexpectedReport(report: report) }
        }
        var unsent: [Data] = []
        for _ in 0..<more { unsent.append(try await read()) }
        return (sink, unsent)
    }

    /// What an INLINE pull of the file at `path`, served and landed in memory, publishes.
    func inlinePull(of path: String) async throws -> LandedItem? {
        let fileSystem = POSIXTreeFileSystem()
        let source = ItemSourceAdapter(fileSystem: fileSystem, logger: Self.logger) { _, _, _, _ in
            .success(.tree(path: path))
        }
        let sink = ItemSinkAdapter(fileSystem: fileSystem, decodingWorkers: 1)
        let order = try sink.order(
            token: Data(count: 16), item: 0, representation: 0, byteCeiling: 1 << 30, landing: .memory)
        var representation = Representation()
        representation.storage = .inline
        let (sources, sourceReporter) = Inbox<ItemSourceInput>.make {
            ItemSourceReporter(ItemConnection(role: .sessionPeer), $0)
        }
        let (sinks, sinkReporter) = Inbox<ItemSinkInput>.make { ItemSinkReporter(ItemConnection(role: .host), $0) }
        source.handle(.serve(Self.id, .clipboard, order.request, representation), reporter: sourceReporter)
        defer { source.handle(.release(Self.id), reporter: sourceReporter) }
        sink.handle(.begin(Self.id, order, representation), reporter: sinkReporter)
        while true {
            source.handle(.read(Self.id, maxBytes: WireConstants.maxRawDataPayload), reporter: sourceReporter)
            let read = try await sources.next()
            switch read {
            case .bytes(_, let bytes, _)?:
                sink.handle(.bytes(Self.id, bytes), reporter: sinkReporter)
            case .finished?:
                sink.handle(.finish(Self.id), reporter: sinkReporter)
            default:
                throw SourceEnded(read: read)
            }
            let report = try await sinks.next()
            guard case .consumed? = report else { throw UnexpectedReport(report: report) }
            guard case .finished? = read else { continue }
            let verified = try await sinks.next()
            guard case .verified? = verified else { throw UnexpectedReport(report: verified) }
            sink.handle(.commit(Self.id), reporter: sinkReporter)
            let published = try await sinks.next()
            guard case .published(_, let landed)? = published else { throw UnexpectedReport(report: published) }
            return landed
        }
    }

    /// The source answered a read with no bytes.
    struct SourceEnded: Error {
        let read: ItemSourceInput?
    }

    /// The sink answered a pull's bytes with something other than their consumption.
    struct UnexpectedReport: Error {
        let report: ItemSinkInput?
    }

    /// The error a serve of `content` as a representation of `storage`, read through `fileSystem`, fails with, or nil
    /// when it does not.
    func serveFailure(
        _ content: Result<ItemContent, WireError>, _ storage: Representation.Storage, ceiling: UInt64 = 1 << 30,
        on fileSystem: some TreeFileSystem & Sendable, logger: KernovaLogger = Bench.logger
    ) async throws -> WireError? {
        let source = ItemSourceAdapter(fileSystem: fileSystem, logger: logger) { _, _, _, _ in content }
        var request = PullRequest()
        request.byteCeiling = ceiling
        var representation = Representation()
        representation.storage = storage
        let (sources, reporter) = Inbox<ItemSourceInput>.make { ItemSourceReporter(ItemConnection(role: .host), $0) }
        source.handle(.serve(Self.id, .clipboard, request, representation), reporter: reporter)
        while true {
            source.handle(.read(Self.id, maxBytes: WireConstants.maxRawDataPayload), reporter: reporter)
            switch try await sources.next() {
            case .failed(_, let error)?: return error
            case .bytes?: continue
            default: return nil
            }
        }
    }
}

/// The reports an adapter makes, in order, awaited one at a time.
struct Inbox<Element: Sendable>: Sendable {
    private let stream: AsyncStream<Element>

    static func make<Reporter>(_ reporter: (@escaping @Sendable (Element) -> Void) -> Reporter) -> (Inbox, Reporter) {
        let (stream, continuation) = AsyncStream<Element>.makeStream()
        return (Inbox(stream: stream), reporter { continuation.yield($0) })
    }

    /// The next report, or `nil` once the reporter is gone.
    func next(fileID: String = #fileID, line: Int = #line) async throws -> Element? {
        let stream = stream
        return try await Backstop("Inbox.next()", fileID: fileID, line: line).run {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
    }
}
#endif
