#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaClipboardItems
import KernovaLogging
import KernovaSynchronization
import KernovaWire

/// An X11 server's CLIPBOARD as a clipboard end's ``PlatformClipboard``, through one connection: the selection as
/// ``X11SelectionEngine`` holds it, fed the server's packets in the order the server sent them and every call made
/// here, its requests sent in the order it numbered them.
///
/// X11 keeps nothing beside the owner, so a retraction of either withdrawal empties the clipboard. One flavor of a
/// holding or a publication is at most one request's worth of bytes: an owner's `INCR` property fails its serve, and a
/// consumer's ask for more is refused.
@MainActor
public final class X11SelectionClipboard: PlatformClipboard {
    public let vocabulary: any ClipboardTypeVocabulary = X11TypeVocabulary()
    public var onAskRefused: (@MainActor (_ limitBytes: Int?) -> Void)?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "X11Clipboard")

    private let setup: X11Setup
    private let channel: X11Channel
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
    private var serves: [Int: CheckedContinuation<X11SelectionEngine.Served, Never>] = [:]
    private var nextCall = 0
    /// Every holding source waiting to hear the clipboard move on from it.
    private var waitingSources: [X11HoldingSource] = []
    private var observers: [(observation: Weak<Observation>, changed: @MainActor () -> Void)] = []

    /// The clipboard of `connection`'s server, which it starts reading; `connectionLost` hears once that the
    /// connection ended, every publication and holding gone with it, unless it ended after ``close()`` began.
    public init(connection: X11Connection, connectionLost: @escaping @MainActor () -> Void) {
        let inbox = MainActorInbox()
        let target = Target()
        self.inbox = inbox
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

    public var ownGeneration: ClipboardGeneration? { engine.ownGeneration.map(ClipboardGeneration.init) }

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
    /// nothing when its text is empty.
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
        case .holds(let holder, let flavors):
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
    /// server has taken every request this clipboard sent, or once the connection has ended, and closes the
    /// connection without calling `connectionLost`.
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
        for serve in serves.values { serve.resume(returning: .unavailable) }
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
            case .serveEnded(let id, let served):
                serves.removeValue(forKey: id)?.resume(returning: served)
            case .pull(let id, let publication, let item, let representation):
                let inbox = inbox
                publications[publication]?.publication.puller.pullBytes(item: item, representation: representation) {
                    [weak self] bytes in
                    inbox.send { self?.pulled(id, bytes) }
                }
            case .askRefused(let limitBytes):
                Self.logger.log(.notice, "A consumer asked for more bytes than one X11 request carries: refused")
                onAskRefused?(limitBytes)
            }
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

    fileprivate func serve(
        _ holder: X11SelectionEngine.Holder, target: X11Atom
    ) async -> X11SelectionEngine.Served {
        await withCheckedContinuation { continuation in
            nextCall += 1
            serves[nextCall] = continuation
            guard !ended else { return drain() }
            apply(engine.handle(.serve(id: nextCall, holder, target: target)))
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

    func serve(_ route: ClipboardRoute) async throws(ClipboardServeError) -> ClipboardServed {
        guard let clipboard, clipboard.currentGeneration == generation, let holder,
            let target = UInt32(exactly: route.number)
        else { throw .unavailable }
        switch await clipboard.serve(holder, target: X11Atom(target)) {
        case .bytes(let bytes): return ClipboardServed(.bytes(bytes))
        case .unavailable: throw .unavailable
        case .readFailed: throw .readFailed
        }
    }

    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        guard let clipboard, clipboard.currentGeneration == generation else { return handler() }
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
