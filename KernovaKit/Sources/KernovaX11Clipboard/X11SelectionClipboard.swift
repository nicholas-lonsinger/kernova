#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaClipboardItems
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// An X11 server's CLIPBOARD as a clipboard end's ``PlatformClipboard``, through one connection: the selection as
/// ``X11SelectionEngine`` holds it, fed the server's packets in the order the server sent them and every call made
/// here, its requests sent in the order it numbered them.
///
/// X11 keeps nothing beside the owner, so a retraction of either withdrawal empties the clipboard. A holding's flavor
/// its owner answers by `INCR` is spilled to a file under the staging root as it arrives, up to the pull's ceiling, and
/// served mapped.
@MainActor
public final class X11SelectionClipboard: PlatformClipboard {
    public let vocabulary: any ClipboardTypeVocabulary = X11TypeVocabulary()
    /// Never called: an X11 consumer is answered whatever it asks for.
    public var onAskRefused: (@MainActor () -> Void)?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "X11Clipboard")

    private let setup: X11Setup
    private let channel: X11Channel
    private let stagingRoot: ProcessStagingRoot
    private let connectionLost: @MainActor () -> Void
    private let inbox: MainActorInbox
    private var engine: X11SelectionEngine
    /// Nothing more is published, read or served: the connection ended, or ``close()`` began.
    private var ended = false
    private var closing: CheckedContinuation<Void, Never>?
    private var publications: [Int: (publication: ClipboardPublication, released: @MainActor @Sendable () -> Void)] =
        [:]
    private var nextPublication = 0
    /// Each read waiting, to hear what it found and the generation it found it at.
    private var reads: [Int: CheckedContinuation<(X11SelectionEngine.Reading, Int), Never>] = [:]
    private var serves: [Int: Serve] = [:]
    private var nextCall = 0
    /// Every holding source waiting to hear the clipboard move on from it.
    private var waitingSources: [X11HoldingSource] = []
    private var observers: [(observation: Weak<Observation>, changed: @MainActor () -> Void)] = []
    /// Ticks the engine while it waits on the clock.
    private var clock: Task<Void, Never>?

    /// A serve waiting: what hears its end, the most bytes it keeps, and the file its `INCR` chunks go to.
    private struct Serve {
        let continuation: CheckedContinuation<Result<Data, ClipboardServeError>, Never>
        let byteCeiling: UInt64
        var spill: X11ReadSpill?
    }

    /// The clipboard of `connection`'s server, which it starts reading, spilling what it reads by `INCR` under
    /// `stagingRoot`; `connectionLost` hears once that the connection ended, every publication and holding gone with
    /// it, unless it ended after ``close()`` began.
    public init(
        connection: X11Connection, stagingRoot: ProcessStagingRoot, connectionLost: @escaping @MainActor () -> Void
    ) {
        let inbox = MainActorInbox()
        let target = Target()
        self.inbox = inbox
        self.stagingRoot = stagingRoot
        setup = connection.setup
        channel = connection.start(
            received: { packets in inbox.send { target.clipboard?.received(packets) } },
            ended: { reason in inbox.send { target.clipboard?.lost(reason) } })
        self.connectionLost = connectionLost
        engine = X11SelectionEngine(setup: connection.setup)
        target.clipboard = self
        apply(engine.handle(.start))
    }

    public var generation: ClipboardGeneration { ClipboardGeneration(engine.generation) }

    public var holdsOwnWrite: Bool { engine.ownGeneration == engine.generation }

    public var glance: ClipboardGlance {
        let glance = engine.glance
        return ClipboardGlance(isEmpty: glance.isEmpty, marks: ClipboardMarks(concealed: glance.concealed))
    }

    public func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        let observation = Observation()
        observers.append((Weak(observation), changed))
        return observation
    }

    /// What the selection holds, each flavor its target's: a holding of plain text alone is measured first, and holds
    /// nothing when its text is empty; unanswered when its owner leaves the read quiet through the engine's deadline.
    public func read() async -> ClipboardReading {
        let (reading, generation) = await withCheckedContinuation { continuation in
            nextCall += 1
            reads[nextCall] = continuation
            guard !ended else { return drain() }
            apply(engine.handle(.read(id: nextCall)))
        }
        switch reading {
        case .ownPublication:
            return .ownPublication
        case .unanswered:
            Self.logger.log(.notice, "The clipboard's owner did not answer a read in time: what it holds was not read")
            return .unanswered
        case .holds(let holder, let flavors):
            if holder != nil, flavors.isEmpty {
                Self.logger.log(
                    .notice, "The clipboard's owner holds nothing this side carries: no target it reads, or empty text")
            }
            let source = X11HoldingSource(clipboard: self, generation: generation, holder: holder)
            let held = flavors.map { flavor in
                var type = TypeDescriptor()
                type.mime = flavor.mime
                return ClipboardHeldFlavor(type: type, route: ClipboardRoute(Int(flavor.target.rawValue)))
            }
            return .holds(
                ClipboardHolding(
                    glance: ClipboardGlance(isEmpty: held.isEmpty),
                    items: held.isEmpty ? [] : [.copied(flavors: held, files: [], lost: [])], source: source))
        }
    }

    /// Owns the selection with the publication's item — on a clipboard of one item the plan gives one — as every
    /// target each of its flavors is offered as.
    public func publish(
        _ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        guard !ended else { return false }
        nextPublication += 1
        let id = nextPublication
        var offered: [X11SelectionEngine.Offered] = []
        for item in publication.items {
            for case .inline(let name, let representation) in item.flavors {
                for target in setup.atoms.targets(offering: name)
                where !offered.contains(where: { $0.target == target }) {
                    offered.append(.init(target: target, item: item.index, representation: representation))
                }
            }
        }
        apply(engine.handle(.publish(id: id, concealed: publication.concealed, offered: offered)))
        guard !ended else { return false }
        publications[id] = (publication, released)
        inbox.send { [weak self] in self?.changed() }
        return true
    }

    /// Sets the owner to None for either withdrawal: X11 keeps nothing beside the owner.
    public func retract(
        servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal
    ) -> ClipboardRetraction? {
        guard !ended, let id = engine.standingPublication, publications[id]?.publication.offer == token else {
            return nil
        }
        apply(engine.handle(.retract(id: id)))
        inbox.send { [weak self] in self?.changed() }
        return .cleared
    }

    /// Ends this clipboard as the connection's end would — every read and serve waiting ends, every publication is
    /// released, and every consumer waiting on a paste is refused — and gives the selection up; returns once the
    /// server has taken every request this clipboard sent and every `INCR` transfer has ended, the consumer's
    /// streamed to its end and the owner's read and discarded to theirs, or been cut off by the engine's closing
    /// deadline, or once the connection has ended, and closes the connection without calling `connectionLost`.
    public func close() async {
        guard !ended else { return }
        drain()
        await withCheckedContinuation { continuation in
            closing = continuation
            apply(engine.handle(.close))
        }
        channel.close()
    }

    // MARK: The engine

    private func received(_ packets: [X11Packet]) {
        for packet in packets { apply(engine.handle(.packet(packet))) }
    }

    private func pulled(_ id: Int, _ bytes: Data?) {
        guard !ended else { return }
        apply(engine.handle(.pulled(id: id, bytes)))
    }

    private func lost(_ reason: String) {
        end("The X11 connection ended: \(reason)")
    }

    /// The connection is gone, with every publication and holding: what waits ends, and `connectionLost` hears it
    /// unless a close was under way.
    private func end(_ reason: String) {
        if let closing {
            Self.logger.log(
                .notice, "\(reason, privacy: .public), before the server took what this clipboard sent as it closed")
            closing.resume()
            self.closing = nil
        }
        guard !ended else { return }
        Self.logger.log(.error, "\(reason, privacy: .public)")
        drain()
        connectionLost()
    }

    /// Ends every read and serve this clipboard was asked for and releases every publication, whatever the engine
    /// holds of them: nothing more is published, read or served.
    private func drain() {
        ended = true
        let reads = reads
        self.reads = [:]
        for read in reads.values { read.resume(returning: (.holds(nil, []), engine.generation)) }
        let serves = serves
        self.serves = [:]
        for serve in serves.values {
            serve.spill?.discard()
            serve.continuation.resume(returning: .failure(.unavailable))
        }
        let publications = publications
        self.publications = [:]
        for publication in publications.values { publication.released() }
    }

    /// Sends `outputs`' requests, then carries out the rest in order; once ended, only what ends a close.
    private func apply(_ outputs: [X11SelectionEngine.Output]) {
        channel.send(
            outputs.compactMap { output in
                if case .request(let request) = output { request } else { nil }
            })
        for output in outputs {
            switch output {
            case .closed:
                closing?.resume()
                closing = nil
            case .failed(let reason):
                channel.close()
                end("The X11 connection is ended: \(reason)")
            case _ where ended, .request:
                break
            case .released(let id):
                publications.removeValue(forKey: id)?.released()
            case .replaced:
                changed()
            case .readEnded(let id, let reading):
                reads.removeValue(forKey: id)?.resume(returning: (reading, engine.generation))
            case .serveChunk(let id, let chunk):
                spill(chunk, of: id)
            case .serveEnded(let id, let served):
                serveEnded(id, served)
            case .pull(let id, let publication, let item, let representation):
                let inbox = inbox
                publications[publication]?.publication.puller.pullBytes(item: item, representation: representation) {
                    [weak self] bytes in
                    inbox.send { self?.pulled(id, bytes) }
                }
            }
        }
        runClock()
    }

    /// Ticks the engine every period while it waits on the clock and the connection serves this clipboard or its
    /// close; stops otherwise.
    private func runClock() {
        guard engine.waitsOnClock, !ended || closing != nil else {
            clock?.cancel()
            clock = nil
            return
        }
        guard clock == nil else { return }
        let period = engine.tickNanoseconds
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: period)
                guard !Task.isCancelled, let self else { return }
                apply(engine.handle(.tick))
            }
        }
    }

    // MARK: Serves

    /// Appends `chunk` of serve `id`'s `INCR` answer to its spill, opened at its first chunk; the engine reads the
    /// next once it is written.
    private func spill(_ chunk: Data, of id: Int) {
        guard var serve = serves[id] else { return }
        if serve.spill == nil {
            let directory = stagingRoot.url.appendingPathComponent("x11-reads", isDirectory: true)
            do {
                try stagingRoot.createDirectory(at: directory)
                serve.spill = try X11ReadSpill(in: directory)
                Self.logger.log(.notice, "A holding's owner answers by INCR: its chunks go to a spill as they come")
            } catch {
                Self.logger.log(
                    .error, "Cannot spill a copy read by INCR: \(String(describing: error), privacy: .public)")
                return fail(id, .readFailed)
            }
            serves[id] = serve
        }
        let inbox = inbox
        serve.spill?.write(chunk) { [weak self] written in
            inbox.send { self?.spilled(id, written: written) }
        }
    }

    private func spilled(_ id: Int, written: Bool) {
        guard serves[id] != nil else { return }
        guard written else {
            Self.logger.log(.error, "Cannot write a copy read by INCR to its spill")
            return fail(id, .readFailed)
        }
        apply(engine.handle(.taken(id: id)))
    }

    /// Ends serve `id` with `error`: its spill goes, and the engine reads what its owner still sends and discards it.
    private func fail(_ id: Int, _ error: ClipboardServeError) {
        guard let serve = serves.removeValue(forKey: id) else { return }
        serve.spill?.discard()
        serve.continuation.resume(returning: .failure(error))
        apply(engine.handle(.abandon(id: id)))
    }

    private func serveEnded(_ id: Int, _ served: X11SelectionEngine.Served) {
        guard let serve = serves.removeValue(forKey: id) else { return }
        let continuation = serve.continuation
        if case .incremental = served, let spill = serve.spill {
            let logger = Self.logger
            return spill.finish { bytes in
                logger.log(
                    .notice, "Read \(bytes?.count ?? 0, privacy: .public) bytes by INCR; served from the spill mapped")
                continuation.resume(returning: bytes.map { .success($0) } ?? .failure(.readFailed))
            }
        }
        serve.spill?.discard()
        switch served {
        case .bytes(let bytes): continuation.resume(returning: .success(bytes))
        case .incremental: continuation.resume(returning: .success(Data()))
        case .tooLarge: continuation.resume(returning: .failure(.tooLarge(limitBytes: serve.byteCeiling)))
        case .unavailable: continuation.resume(returning: .failure(.unavailable))
        case .readFailed: continuation.resume(returning: .failure(.readFailed))
        }
    }

    /// The clipboard moved on: each holding it moved on from hears it, then every observer.
    private func changed() {
        let current = engine.generation
        let movedOn = waitingSources.filter { $0.generation != current }
        waitingSources.removeAll { $0.generation != current }
        for source in movedOn { source.movedOn() }
        observers.removeAll { $0.observation.value == nil }
        for observer in observers where observer.observation.value != nil {
            observer.changed()
        }
    }

    /// The clipboard the connection's closures reach once it is built.
    @MainActor
    private final class Target {
        weak var clipboard: X11SelectionClipboard?
    }

    // MARK: Holdings

    fileprivate var currentGeneration: Int { engine.generation }

    /// `holder`'s `target`, no more than `byteCeiling` bytes of it; a cancelled serve ends at once, and what its owner
    /// still sends is read and discarded.
    fileprivate func serve(
        _ holder: X11SelectionEngine.Holder, target: X11Atom, byteCeiling: UInt64
    ) async -> Result<Data, ClipboardServeError> {
        nextCall += 1
        let id = nextCall
        let inbox = inbox
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                serves[id] = Serve(continuation: continuation, byteCeiling: byteCeiling)
                guard !ended else { return drain() }
                apply(
                    engine.handle(.serve(id: id, holder, target: target, ceiling: Int(clamping: byteCeiling))))
            }
        } onCancel: { [weak self] in
            inbox.send { self?.fail(id, .unavailable) }
        }
    }

    fileprivate func waitsForMoveOn(_ source: X11HoldingSource) {
        guard !waitingSources.contains(where: { $0 === source }) else { return }
        waitingSources.append(source)
    }

    private final class Observation: ClipboardObservation {}
}

/// What another client's holding of the selection serves, while the clipboard holds it.
@MainActor
private final class X11HoldingSource: ClipboardHoldingSource {
    let generation: Int
    private weak var clipboard: X11SelectionClipboard?
    private let holder: X11SelectionEngine.Holder?
    private var onMovedOn: [@MainActor () -> Void] = []

    init(clipboard: X11SelectionClipboard, generation: Int, holder: X11SelectionEngine.Holder?) {
        self.clipboard = clipboard
        self.generation = generation
        self.holder = holder
    }

    /// Whether the clipboard still holds what this holding was read from.
    private var stands: Bool { clipboard?.currentGeneration == generation }

    /// Serves `route` from `holder`: a serve the engine ends unavailable once the selection moved on ends as that
    /// move, ``ClipboardServeError/movedOn``.
    func serve(_ route: ClipboardRoute, byteCeiling: UInt64) async throws(ClipboardServeError) -> ClipboardServed {
        guard let clipboard, stands else { throw .movedOn }
        guard let holder, let target = UInt32(exactly: route.number) else { throw .unavailable }
        let served = await clipboard.serve(holder, target: X11Atom(target), byteCeiling: byteCeiling)
        if case .failure(.unavailable) = served, !stands { throw .movedOn }
        return ClipboardServed(.bytes(try served.get()))
    }

    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        guard let clipboard, stands else { return handler() }
        onMovedOn.append(handler)
        clipboard.waitsForMoveOn(self)
    }

    /// The clipboard moved on: every handler waiting hears it, once.
    func movedOn() {
        let handlers = onMovedOn
        onMovedOn = []
        for handler in handlers { handler() }
    }
}

/// A weak reference.
private struct Weak<Value: AnyObject> {
    weak var value: Value?

    init(_ value: Value) {
        self.value = value
    }
}
#endif
