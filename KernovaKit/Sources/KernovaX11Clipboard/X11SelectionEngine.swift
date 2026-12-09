#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// CLIPBOARD as one X11 client holds it: a value only ``handle(_:)`` moves, fed the server's packets in the order the
/// server sent them and this client's calls, giving back the requests to send in the order given and what the calls
/// and packets came to.
///
/// ``generation`` moves once per replacement another client makes, and once per own write, which ``ownGeneration``
/// names; who held the selection at ``Input/start`` moves nothing. A read waits while an owner change is unresolved. A
/// serve fails rather than answer from a holding other than the one it names, and a consumer's request is answered
/// only from the publication standing on the window it names.
///
/// A flavor of more bytes than one request carries crosses by `INCR` (ICCCM §2.7.2) both ways, and a transfer begun
/// runs to its end whatever changes meanwhile (ICCCM §2.2): an answer streams every chunk of the bytes its pull
/// brought, and an owner's `INCR` answer is read to its chunk of no bytes, the chunks discarded once nothing wants them.
public struct X11SelectionEngine: Hashable, Sendable {
    /// A target a publication is offered as, and the representation of the far side's item that serves it.
    public struct Offered: Hashable, Sendable {
        public let target: X11Atom
        public let item: Int
        public let representation: Int

        public init(target: X11Atom, item: Int, representation: Int) {
            self.target = target
            self.item = item
            self.representation = representation
        }
    }

    /// Another client's holding of the selection: `owner`, offering what its `TARGETS` named.
    public struct Holder: Hashable, Sendable {
        public let owner: X11Window
        /// The timestamp of the latest owner change this client had read when it was resolved, when that change named
        /// `owner`; 0 (`CurrentTime`) otherwise.
        public let time: UInt32
        /// The count of owner changes read and own writes made when it was resolved: it tells two holdings apart.
        let stamp: Int
        /// The targets it named that the vocabulary has.
        let targets: [X11Atom]
    }

    /// One flavor a holding offers, and the target that serves it.
    public struct Flavor: Hashable, Sendable {
        public let mime: String
        public let target: X11Atom
    }

    /// What a read found.
    public enum Reading: Hashable, Sendable {
        case ownPublication
        /// `holder`'s flavors, or no flavor at all: nothing holds the selection, or nothing it holds is carried.
        case holds(Holder?, [Flavor])
    }

    /// What a serve of a holder's target came to.
    public enum Served: Hashable, Sendable {
        /// Its bytes, the owner's one property.
        case bytes(Data)
        /// Its bytes, the owner's `INCR` chunks: the ``Output/serveChunk(id:_:)`` of the serve before this, in order.
        case incremental
        /// The owner answered with more bytes than the serve keeps; what came is not kept.
        case tooLarge
        /// The holder no longer holds the selection, or refused the target.
        case unavailable
        /// The owner answered with a property longer than one read takes.
        case readFailed
    }

    public enum Input: Hashable, Sendable {
        /// The first input: selects owner changes and asks who holds the selection.
        case start
        case packet(X11Packet)
        /// Publication `id`, which owns through a window of its own.
        case publish(id: Int, concealed: Bool, offered: [Offered])
        /// Withdraws publication `id`, which stands (``standingPublication``).
        case retract(id: Int)
        case read(id: Int)
        /// Serves `holder`'s `target`, keeping no more than `ceiling` bytes of it.
        case serve(id: Int, Holder, target: X11Atom, ceiling: Int)
        /// Serve `id`'s latest chunk (``Output/serveChunk(id:_:)``) is taken: its next is read.
        case taken(id: Int)
        /// Serve `id` is no longer wanted: nothing more is output for it, and its owner's answer is read and discarded.
        case abandon(id: Int)
        /// Pull `id` (``Output/pull(id:publication:item:representation:)``) got `bytes`, or nil when it failed.
        case pulled(id: Int, Data?)
        /// Refuses every consumer waiting on a pull, abandons every serve, gives the selection up, retracting the
        /// publication standing, and asks for ``Output/closed`` once the server has taken that and every request given
        /// before, and no transfer is in flight.
        case close
    }

    public enum Output: Hashable, Sendable {
        case request(X11Request)
        /// Publication `id` no longer stands.
        case released(Int)
        /// Another client's change replaced what the selection held: the generation moved.
        case replaced
        case readEnded(id: Int, Reading)
        /// The next chunk of serve `id`'s `INCR` answer; the one after it is read once this one is
        /// ``Input/taken(id:)``.
        case serveChunk(id: Int, Data)
        case serveEnded(id: Int, Served)
        /// A consumer asked for the representation `representation` of the far side's item `item`, which publication
        /// `publication` offers: its bytes come back as ``Input/pulled(id:_:)``.
        case pull(id: Int, publication: Int, item: Int, representation: Int)
        /// The server has taken every request given before ``Input/close``, and its retraction, and no transfer is in
        /// flight.
        case closed
        /// The server broke the protocol, refused a request on this client's own resources, or left it no resource
        /// id: the connection must end, and nothing more is handled.
        case failed(String)
    }

    private enum Standing: Hashable {
        /// Before the server's first answer of who holds the selection.
        case unresolved
        case nothing
        case others(Holder)
        case publication(Publication)
        /// This client set the owner to None.
        case cleared
    }

    private struct Publication: Hashable {
        let id: Int
        let window: X11Window
        let concealed: Bool
        let offered: [Offered]
        /// Its acquisition time, once its window's `PropertyNotify` gave it.
        var time: UInt32?
    }

    /// The latest own write, waiting for a timestamp from `timeFrom`'s `PropertyNotify`.
    private struct PendingWrite: Hashable {
        let write: Int
        let timeFrom: X11Window
        /// The window it makes the owner, or None.
        let owner: X11Window
    }

    private struct OwnerChange: Hashable {
        let owner: X11Window
        let time: UInt32
    }

    /// An owner change read and not yet resolved by its `TARGETS`.
    private struct Resolution: Hashable {
        let owner: X11Window
        let time: UInt32
        let stamp: Int
        /// The owner this client found at its start: resolving it moves nothing.
        let initial: Bool
    }

    /// A conversion into a window of its own, destroyed once its owner is done with it: when the owner refused,
    /// answered with one property, or ended its `INCR` answer.
    private struct Conversion: Hashable {
        let requestor: X11Window
        var purpose: Purpose
        var stage = Stage.converting

        enum Purpose: Hashable {
            case targets(Resolution)
            /// Measures `holder`'s only flavor, plain text, for read `read`.
            case size(read: Int, Holder, [Flavor])
            /// Serves serve `id`, keeping no more than `ceiling` bytes; `taken` of them were output.
            case serve(id: Int, ceiling: Int, taken: Int)
            /// Nothing wants the answer: it is discarded unread, an `INCR` one read to its end.
            case abandoned

            /// Whether it serves serve `id`.
            func serves(_ id: Int) -> Bool {
                if case .serve(id, _, _) = self { true } else { false }
            }
        }

        enum Stage: Hashable {
            /// Waiting for the owner's `SelectionNotify`.
            case converting
            /// The `GetProperty` of the owner's answer is in flight.
            case answered
            /// The owner answers by `INCR`.
            case incremental(Incremental)
        }

        enum Incremental: Hashable {
            /// Waiting for the owner's next chunk.
            case awaitingChunk
            /// The `GetProperty` that takes the owner's chunk and deletes it is in flight.
            case reading
            /// The serve's latest chunk is not yet taken; `chunkWaiting` once the owner's next has arrived.
            case sinking(chunkWaiting: Bool)
        }

        var isServe: Bool {
            if case .serve = purpose { true } else { false }
        }
    }

    /// A consumer's request of a publication: waiting for its pull, then, when its bytes are more than one request
    /// carries, streamed by `INCR`.
    private struct Answer: Hashable {
        let id: Int
        let publication: Int
        let request: X11SelectionRequest
        let property: X11Atom
        var stage = Stage.pulling

        enum Stage: Hashable {
            case pulling
            /// Chunk `next` of `bytes` goes once the requestor deletes the property; after the last, a chunk of no
            /// bytes ends the transfer.
            case streaming(Data, X11IncrementalChunks, next: Int)
        }

        var isStreaming: Bool {
            if case .streaming = stage { true } else { false }
        }
    }

    private struct Awaited: Hashable {
        let sequence: UInt64
        let purpose: Purpose

        enum Purpose: Hashable {
            /// The `GetSelectionOwner` behind write `write`, which made `expected` the owner; nil for the start's.
            case owner(write: Int, expected: X11Window?)
            /// The `GetProperty` of the conversion into `requestor`.
            case property(requestor: X11Window)
            /// The `GetSelectionOwner` behind every request given before ``Input/close``.
            case barrier
            /// A request answering the consumer that created `requestor`, whose error is the consumer having gone.
            case answer(requestor: X11Window)
        }

        var expectsReply: Bool {
            if case .answer = purpose { false } else { true }
        }
    }

    /// How far ``Input/close`` has come.
    private enum Closing: Hashable {
        /// The barrier follows the retraction once it has its timestamp.
        case awaitingRetraction
        case barrierSent
        /// The server took every request through the latest barrier, numbered so: ``Output/closed`` follows once no
        /// transfer is in flight and no request went after it.
        case serverTook(UInt64)
        case closed
    }

    private static let ownerChangeMask: UInt32 = 0b111
    private static let propertyChangeMask: UInt32 = 0x0040_0000
    private static let structureNotifyMask: UInt32 = 0x0002_0000
    /// A `ChangeProperty`'s fixed bytes with the extended length: what one request carries beside its data.
    private static let changePropertyOverhead = 28
    /// The 4-byte units a `GetProperty` of an `INCR` chunk reads: all of any chunk one request wrote.
    private static let chunkReadUnits: UInt32 = 0x1FFF_FFFF
    /// The least maximum request a server must take: one of each chunk ``X11IncrementalChunks`` cuts.
    static let leastMaximumRequestBytes = 2 * X11IncrementalChunks.chunkBytes - 1 + changePropertyOverhead

    private let setup: X11Setup
    private var sent: UInt64
    private var allocated: UInt32 = 0
    private var control = X11Window.none
    private var awaiting: [Awaited] = []
    private var broken = false

    private var count = 0
    private var ownCount: Int?
    private var standing = Standing.unresolved
    /// Every owner change read and every own write.
    private var changes = 0
    private var latestWrite = 0
    /// Whether the reply confirming ``latestWrite`` arrived; owner changes read before it are dropped.
    private var confirmed = false
    /// The latest owner change read, dropped or not.
    private var lastChange: OwnerChange?
    private var resolution: Resolution?
    private var pendingWrite: PendingWrite?
    /// The window the latest `SetSelectionOwner` sent named, which may own the selection until the next is sent.
    private var owning: X11Window?
    /// Windows that may own the selection, destroyed once the next `SetSelectionOwner` is sent: destroying an owner
    /// has GNOME's clipboard manager own a copy of what it read.
    private var retiring: [X11Window] = []
    private var conversions: [Conversion] = []
    /// Reads waiting for the selection's holder to be resolved.
    private var waiting: [Int] = []
    private var answers: [Answer] = []
    private var nextAnswer = 0
    private var closing: Closing?

    /// An engine over the connection `setup` describes, whose maximum request is at least
    /// ``leastMaximumRequestBytes``.
    public init(setup: X11Setup) {
        self.setup = setup
        sent = setup.requestsSent
    }

    /// Counts replacements, this client's writes among them.
    public var generation: Int { count }

    /// The generation this client's latest write left.
    public var ownGeneration: Int? { ownCount }

    /// Whether the selection holds nothing carried, and whether what it holds is concealed.
    public var glance: (isEmpty: Bool, concealed: Bool) {
        switch standing {
        case .publication(let publication): (false, publication.concealed)
        case .others(let holder): (flavors(of: holder).isEmpty, false)
        case .unresolved, .nothing, .cleared: (true, false)
        }
    }

    /// The publication standing.
    public var standingPublication: Int? {
        if case .publication(let publication) = standing { publication.id } else { nil }
    }

    /// The most bytes one property answers with; more go by `INCR`.
    private var answerLimit: Int { setup.maximumRequestBytes - Self.changePropertyOverhead }

    public mutating func handle(_ input: Input) -> [Output] {
        var outputs: [Output] = []
        guard !broken else { return outputs }
        switch input {
        case .start: start(&outputs)
        case .packet(let packet): receive(packet, &outputs)
        case .publish(let id, let concealed, let offered):
            guard let window = allocate(&outputs) else { break }
            publish(Publication(id: id, window: window, concealed: concealed, offered: offered), &outputs)
        case .retract(let id): retract(id, &outputs)
        case .read(let id): evaluate(read: id, &outputs)
        case .serve(let id, let holder, let target, let ceiling): serve(id, holder, target, ceiling, &outputs)
        case .taken(let id): taken(id, &outputs)
        case .abandon(let id): abandon(serve: id, &outputs)
        case .pulled(let id, let bytes): pulled(id, bytes, &outputs)
        case .close: close(&outputs)
        }
        return outputs
    }

    // MARK: Requests and replies

    private mutating func send(_ request: X11Request, _ purpose: Awaited.Purpose? = nil, _ outputs: inout [Output]) {
        sent += 1
        if let purpose { awaiting.append(Awaited(sequence: sent, purpose: purpose)) }
        outputs.append(.request(request))
    }

    /// A resource id this client has not used, or none, the connection failed, when the server's range is spent: an id
    /// is used once, so no other client can address a window of this client's by an id it held before.
    private mutating func allocate(_ outputs: inout [Output]) -> X11Window? {
        allocated += 1
        let shift = UInt32(setup.resourceMask.trailingZeroBitCount)
        let (shifted, overflow) = allocated.multipliedReportingOverflow(by: 1 << shift)
        guard !overflow, shifted & ~setup.resourceMask == 0 else {
            fail("every resource id the server gave is in use", &outputs)
            return nil
        }
        return X11Window(setup.resourceBase | shifted)
    }

    private mutating func destroy(_ window: X11Window, _ outputs: inout [Output]) {
        send(.destroyWindow(window), nil, &outputs)
    }

    private mutating func fail(_ reason: String, _ outputs: inout [Output]) {
        broken = true
        outputs.append(.failed(reason))
    }

    /// The request a packet numbered `sequence` follows, from its low 16 bits: the server has taken none this client
    /// has not sent.
    private func unwrap(_ sequence: UInt16) -> UInt64 {
        sent &- UInt64(UInt16(truncatingIfNeeded: sent) &- sequence)
    }

    /// The server took every request up to `sequence`: no error for an answer before it can follow.
    private mutating func settle(through sequence: UInt64) {
        while let first = awaiting.first, first.sequence < sequence, !first.expectsReply {
            awaiting.removeFirst()
        }
    }

    /// What request `sequence`, answered by a reply or an error, was sent for; nil when no request of that number
    /// awaits one, or one before it went unanswered.
    private mutating func take(_ sequence: UInt64) -> Awaited.Purpose? {
        guard let first = awaiting.first, first.sequence == sequence else { return nil }
        awaiting.removeFirst()
        return first.purpose
    }

    private mutating func receive(_ packet: X11Packet, _ outputs: inout [Output]) {
        switch packet {
        case .reply(let sequence, let reply):
            let sequence = unwrap(sequence)
            settle(through: sequence)
            switch take(sequence) {
            case .owner(let write, let owner):
                guard let current = X11Wire.selectionOwner(reply) else {
                    return fail("a malformed GetSelectionOwner reply", &outputs)
                }
                confirmed(write, expected: owner, current: current, &outputs)
            case .property(let requestor):
                guard let value = X11Wire.property(reply) else {
                    return fail("a malformed GetProperty reply", &outputs)
                }
                read(value, of: requestor, &outputs)
            case .barrier:
                closing = .serverTook(sequence)
                finishClose(&outputs)
            case .answer, nil:
                fail("a reply to request \(sequence), which awaits none", &outputs)
            }
        case .error(let error):
            let sequence = unwrap(error.sequence)
            settle(through: sequence)
            guard case .answer(let requestor) = take(sequence) else {
                return fail(
                    "error \(error.code) for request \(error.majorOpcode).\(error.minorOpcode) on \(error.value)",
                    &outputs)
            }
            dropStreams(to: requestor, &outputs)
        case .event(let sequence, let event):
            settle(through: unwrap(sequence))
            switch event {
            case .ownerChanged(let owner, let selection, let timestamp) where selection == setup.atoms.clipboard:
                ownerChanged(owner, timestamp, &outputs)
            case .selectionRequest(let request):
                answer(request, &outputs)
            case .selectionNotify(_, let requestor, _, _, let property):
                converted(requestor, property, &outputs)
            case .propertyNotify(let window, let atom, let time, false) where atom == setup.atoms.property:
                if let index = conversions.firstIndex(where: { $0.requestor == window }) {
                    chunkArrived(at: index, &outputs)
                } else {
                    timed(window, time, &outputs)
                }
            case .propertyNotify(let window, let atom, _, true):
                deleted(window, atom, &outputs)
            case .destroyNotify(let window):
                dropStreams(to: window, &outputs)
            case .ownerChanged, .propertyNotify, .selectionClear, .other:
                break
            }
        }
    }

    // MARK: Who holds the selection

    private mutating func start(_ outputs: inout [Output]) {
        guard let control = allocate(&outputs) else { return }
        self.control = control
        send(.createWindow(control, parent: setup.root, eventMask: 0), nil, &outputs)
        send(
            .xfixesSelectSelectionInput(
                xfixes: setup.xfixes, window: control, selection: setup.atoms.clipboard, eventMask: Self.ownerChangeMask
            ),
            nil, &outputs)
        send(.getSelectionOwner(setup.atoms.clipboard), .owner(write: 0, expected: nil), &outputs)
    }

    private mutating func ownerChanged(_ owner: X11Window, _ time: UInt32, _ outputs: inout [Output]) {
        changes += 1
        lastChange = OwnerChange(owner: owner, time: time)
        let reads = abandonConversions(&outputs)
        // Read before the reply confirming this client's latest write, which names the owner after it.
        if confirmed { resolve(owner, time: time, initial: false, &outputs) }
        for read in reads { evaluate(read: read, &outputs) }
    }

    /// Resolves `owner`, which holds the selection since `time`: what it holds is the latest change once its
    /// `TARGETS` answer.
    private mutating func resolve(_ owner: X11Window, time: UInt32, initial: Bool, _ outputs: inout [Output]) {
        resolution = nil
        guard owner != .none else {
            return initial ? settle(.nothing, &outputs) : replace(with: .nothing, &outputs)
        }
        let resolution = Resolution(owner: owner, time: time, stamp: changes, initial: initial)
        self.resolution = resolution
        convert(setup.atoms.targets, time: time, for: .targets(resolution), &outputs)
    }

    private mutating func resolved(_ resolution: Resolution, targets: [X11Atom], _ outputs: inout [Output]) {
        self.resolution = nil
        let known = Set(setup.atoms.vocabulary.joined().flatMap(\.targets))
        var seen: Set<X11Atom> = []
        let holder = Holder(
            owner: resolution.owner, time: resolution.time, stamp: resolution.stamp,
            targets: targets.filter { known.contains($0) && seen.insert($0).inserted })
        if resolution.initial { settle(.others(holder), &outputs) } else { replace(with: .others(holder), &outputs) }
    }

    /// Another client's change replaced what the selection held with `standing`.
    private mutating func replace(with standing: Standing, _ outputs: inout [Output]) {
        if case .publication(let publication) = self.standing {
            outputs.append(.released(publication.id))
            destroy(publication.window, &outputs)
            owning = nil
        }
        count += 1
        outputs.append(.replaced)
        settle(standing, &outputs)
    }

    /// The selection holds `standing` from now on: each read waiting on it is answered.
    private mutating func settle(_ standing: Standing, _ outputs: inout [Output]) {
        self.standing = standing
        let reads = waiting
        waiting = []
        for read in reads { evaluate(read: read, &outputs) }
    }

    private mutating func confirmed(
        _ write: Int, expected: X11Window?, current: X11Window, _ outputs: inout [Output]
    ) {
        guard write == latestWrite else { return }
        confirmed = true
        let time = lastChange?.owner == current ? lastChange?.time ?? 0 : 0
        guard let expected else { return resolve(current, time: time, initial: true, &outputs) }
        guard current != expected else { return }
        if case .publication(let publication) = standing, publication.window == owning { owning = nil }
        resolve(current, time: time, initial: false, &outputs)
    }

    // MARK: Own writes

    private mutating func write(_ standing: Standing, _ outputs: inout [Output]) {
        changes += 1
        count += 1
        ownCount = count
        latestWrite += 1
        confirmed = false
        resolution = nil
        waiting += abandonConversions(&outputs)
        if case .publication(let replaced) = self.standing {
            outputs.append(.released(replaced.id))
            if replaced.window == owning {
                retiring.append(replaced.window)
            } else {
                destroy(replaced.window, &outputs)
            }
        }
        settle(standing, &outputs)
    }

    private mutating func publish(_ publication: Publication, _ outputs: inout [Output]) {
        send(.createWindow(publication.window, parent: setup.root, eventMask: Self.propertyChangeMask), nil, &outputs)
        send(
            .changeProperty(
                publication.window, property: setup.atoms.property, type: .integer, format: 32, append: true,
                data: Data()),
            nil, &outputs)
        write(.publication(publication), &outputs)
        pendingWrite = PendingWrite(write: latestWrite, timeFrom: publication.window, owner: publication.window)
    }

    private mutating func retract(_ id: Int, _ outputs: inout [Output]) {
        guard case .publication(let publication) = standing, publication.id == id else { return }
        write(.cleared, &outputs)
        if let time = publication.time {
            pendingWrite = nil
            own(.none, time: time, confirming: latestWrite, &outputs)
        } else {
            pendingWrite = PendingWrite(write: latestWrite, timeFrom: publication.window, owner: .none)
        }
    }

    /// The `PropertyNotify` of a zero-length append to `window`: the server's time, which the pending write takes.
    private mutating func timed(_ window: X11Window, _ time: UInt32, _ outputs: inout [Output]) {
        guard let pending = pendingWrite, pending.timeFrom == window else { return }
        pendingWrite = nil
        if case .publication(var publication) = standing, publication.window == pending.owner {
            publication.time = time
            standing = .publication(publication)
        }
        own(pending.owner, time: time, confirming: pending.write, &outputs)
        if closing == .awaitingRetraction { sendBarrier(&outputs) }
    }

    /// Refuses every consumer waiting on a pull, abandons every serve and retracts the publication standing, then sends
    /// the barrier behind every request so far, or behind the retraction once its timestamp comes. Answers streaming
    /// and `INCR` answers being read run on to their ends.
    private mutating func close(_ outputs: inout [Output]) {
        for answer in answers where !answer.isStreaming { refuse(answer.request, &outputs) }
        answers.removeAll { !$0.isStreaming }
        for index in conversions.indices where conversions[index].isServe { abandon(at: index, &outputs) }
        if let id = standingPublication { retract(id, &outputs) }
        if pendingWrite == nil {
            sendBarrier(&outputs)
        } else {
            closing = .awaitingRetraction
        }
    }

    private mutating func sendBarrier(_ outputs: inout [Output]) {
        closing = .barrierSent
        send(.getSelectionOwner(setup.atoms.clipboard), .barrier, &outputs)
    }

    /// Outputs ``Output/closed`` once no transfer is in flight — no answer streams, and no conversion is left for its
    /// owner to answer into or read to its end: its windows would go with the connection, and Mutter keeps a transfer
    /// to a window that went for the rest of the session (#2264 §6.2) — and the server took every request, a barrier
    /// following those the transfers' ends sent.
    private mutating func finishClose(_ outputs: inout [Output]) {
        guard case .serverTook(let through) = closing, !answers.contains(where: \.isStreaming), conversions.isEmpty
        else { return }
        guard sent == through else { return sendBarrier(&outputs) }
        closing = .closed
        outputs.append(.closed)
    }

    /// Sets the owner to `owner` at `time`, confirmed by the `GetSelectionOwner` behind it; then destroys every
    /// window that owned before.
    private mutating func own(_ owner: X11Window, time: UInt32, confirming write: Int, _ outputs: inout [Output]) {
        send(.setSelectionOwner(owner, selection: setup.atoms.clipboard, time: time), nil, &outputs)
        send(.getSelectionOwner(setup.atoms.clipboard), .owner(write: write, expected: owner), &outputs)
        owning = owner == .none ? nil : owner
        for window in retiring where window != owner { destroy(window, &outputs) }
        retiring = []
    }

    // MARK: Conversions

    /// Converts the selection to `target` into a window of this client's, which hears its property change so an
    /// `INCR` answer can be read.
    private mutating func convert(
        _ target: X11Atom, time: UInt32, for purpose: Conversion.Purpose, _ outputs: inout [Output]
    ) {
        guard let requestor = allocate(&outputs) else { return }
        conversions.append(Conversion(requestor: requestor, purpose: purpose))
        send(.createWindow(requestor, parent: setup.root, eventMask: Self.propertyChangeMask), nil, &outputs)
        send(
            .convertSelection(
                requestor: requestor, selection: setup.atoms.clipboard, target: target, property: setup.atoms.property,
                time: time),
            nil, &outputs)
    }

    /// The owner answered the conversion into `requestor`, writing `property`, or None when it refused.
    private mutating func converted(_ requestor: X11Window, _ property: X11Atom, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.requestor == requestor }),
            conversions[index].stage == .converting
        else { return }
        let conversion = conversions[index]
        guard property != .none else {
            conversions.remove(at: index)
            destroy(requestor, &outputs)
            switch conversion.purpose {
            case .targets(let resolution) where self.resolution == resolution:
                resolved(resolution, targets: [], &outputs)
            case .targets: break
            case .size(let read, let holder, _): outputs.append(.readEnded(id: read, .holds(holder, [])))
            case .serve(let id, _, _): outputs.append(.serveEnded(id: id, .unavailable))
            case .abandoned: break
            }
            return finishClose(&outputs)
        }
        conversions[index].stage = .answered
        let longLength: UInt32
        switch conversion.purpose {
        case .targets, .serve: longLength = UInt32(clamping: setup.maximumRequestBytes / 4)
        case .size, .abandoned: longLength = 0
        }
        // Not deleted here: deleting an `INCR` property starts its transfer, which ``answered(_:at:_:)`` does.
        send(
            .getProperty(requestor, property: property, delete: false, longLength: longLength),
            .property(requestor: requestor), &outputs)
    }

    /// The property a `GetProperty` of the conversion into `requestor` read.
    private mutating func read(_ value: X11PropertyValue, of requestor: X11Window, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.requestor == requestor }) else { return }
        switch conversions[index].stage {
        case .answered: answered(value, at: index, &outputs)
        case .incremental(.reading): chunk(value, at: index, &outputs)
        case .converting, .incremental: break
        }
    }

    /// The owner's answer: one property, which ends the conversion, or `INCR`, whose transfer starts now.
    private mutating func answered(_ value: X11PropertyValue, at index: Int, _ outputs: inout [Output]) {
        let conversion = conversions[index]
        let requestor = conversion.requestor
        let incremental = value.type == setup.atoms.incr
        if incremental {
            // ICCCM §2.7.2: the requestor starts the transfer by deleting the property.
            send(.deleteProperty(requestor, property: setup.atoms.property), nil, &outputs)
            conversions[index].stage = .incremental(.awaitingChunk)
            if !conversion.isServe { conversions[index].purpose = .abandoned }
        } else {
            conversions.remove(at: index)
            destroy(requestor, &outputs)
        }
        switch conversion.purpose {
        case .targets(let resolution):
            guard self.resolution == resolution else { break }
            let targets =
                value.format == 32 && !incremental
                ? stride(from: 0, to: value.value.count - 3, by: 4).map { offset in
                    X11Atom(word(value.value, at: offset))
                } : []
            resolved(resolution, targets: targets, &outputs)
        case .size(let read, let holder, let flavors):
            guard standing == .others(holder), resolution == nil else {
                evaluate(read: read, &outputs)
                break
            }
            // An `INCR` property is the 4 bytes of its lower bound, so it reads as text that is not empty.
            outputs.append(.readEnded(id: read, .holds(holder, value.bytesAfter == 0 ? [] : flavors)))
        case .serve(let id, let ceiling, _):
            if incremental {
                // ICCCM §2.7.2: "a lower bound on the number of bytes of data in the selection".
                let lowerBound = value.format == 32 && value.value.count >= 4 ? Int(word(value.value, at: 0)) : 0
                guard lowerBound > ceiling else { break }
                conversions[index].purpose = .abandoned
                outputs.append(.serveEnded(id: id, .tooLarge))
            } else {
                let served: Served =
                    value.bytesAfter > 0 ? .readFailed : value.value.count > ceiling ? .tooLarge : .bytes(value.value)
                outputs.append(.serveEnded(id: id, served))
            }
        case .abandoned:
            break
        }
        finishClose(&outputs)
    }

    /// The owner wrote its next chunk into the conversion at `index`: read now, or once the serve took its last.
    private mutating func chunkArrived(at index: Int, _ outputs: inout [Output]) {
        switch conversions[index].stage {
        case .incremental(.awaitingChunk): readChunk(at: index, &outputs)
        case .incremental(.sinking(false)): conversions[index].stage = .incremental(.sinking(chunkWaiting: true))
        // The owner's answer itself, or a chunk while the one before is in hand: the owner writes one at a time.
        case .converting, .answered, .incremental(.reading), .incremental(.sinking(true)): break
        }
    }

    /// Takes the owner's chunk, deleting it, which has the owner write the next.
    private mutating func readChunk(at index: Int, _ outputs: inout [Output]) {
        let requestor = conversions[index].requestor
        conversions[index].stage = .incremental(.reading)
        send(
            .getProperty(requestor, property: setup.atoms.property, delete: true, longLength: Self.chunkReadUnits),
            .property(requestor: requestor), &outputs)
    }

    /// The owner's chunk `value` of the conversion at `index`, deleted by its read: a chunk of no bytes ends the
    /// transfer, and every other goes to the serve while it keeps the bytes taken within its ceiling.
    private mutating func chunk(_ value: X11PropertyValue, at index: Int, _ outputs: inout [Output]) {
        let conversion = conversions[index]
        guard value.bytesAfter == 0 else {
            // A read that leaves bytes deletes nothing: delete it here, and serve none of it.
            send(.deleteProperty(conversion.requestor, property: setup.atoms.property), nil, &outputs)
            conversions[index].stage = .incremental(.awaitingChunk)
            if case .serve(let id, _, _) = conversion.purpose {
                conversions[index].purpose = .abandoned
                outputs.append(.serveEnded(id: id, .readFailed))
            }
            return
        }
        guard !value.value.isEmpty else {
            conversions.remove(at: index)
            destroy(conversion.requestor, &outputs)
            if case .serve(let id, _, _) = conversion.purpose { outputs.append(.serveEnded(id: id, .incremental)) }
            return finishClose(&outputs)
        }
        guard case .serve(let id, let ceiling, let taken) = conversion.purpose else {
            conversions[index].stage = .incremental(.awaitingChunk)
            return
        }
        guard value.value.count <= ceiling - taken else {
            conversions[index].purpose = .abandoned
            conversions[index].stage = .incremental(.awaitingChunk)
            return outputs.append(.serveEnded(id: id, .tooLarge))
        }
        conversions[index].purpose = .serve(id: id, ceiling: ceiling, taken: taken + value.value.count)
        conversions[index].stage = .incremental(.sinking(chunkWaiting: false))
        outputs.append(.serveChunk(id: id, value.value))
    }

    /// Serve `id` took its latest chunk.
    private mutating func taken(_ id: Int, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.purpose.serves(id) }),
            case .incremental(.sinking(let chunkWaiting)) = conversions[index].stage
        else { return }
        if chunkWaiting {
            readChunk(at: index, &outputs)
        } else {
            conversions[index].stage = .incremental(.awaitingChunk)
        }
    }

    private mutating func abandon(serve id: Int, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.purpose.serves(id) }) else { return }
        abandon(at: index, &outputs)
    }

    /// Nothing wants the conversion at `index` any more: its answer is discarded, and a chunk of it in hand no longer
    /// holds up the next.
    private mutating func abandon(at index: Int, _ outputs: inout [Output]) {
        conversions[index].purpose = .abandoned
        guard case .incremental(.sinking(let chunkWaiting)) = conversions[index].stage else { return }
        if chunkWaiting {
            readChunk(at: index, &outputs)
        } else {
            conversions[index].stage = .incremental(.awaitingChunk)
        }
    }

    /// Ends every read and serve whose conversion the owner has not answered, an owner change or an own write having
    /// made what it asks for stale: a serve fails, and each read returned is to be answered again from what the
    /// selection holds. The conversion's window stays until its owner answers: an X11 client answering into a window
    /// that is gone is sent an error Xlib's default handler exits on.
    private mutating func abandonConversions(_ outputs: inout [Output]) -> [Int] {
        var reads: [Int] = []
        for index in conversions.indices where conversions[index].stage == .converting {
            switch conversions[index].purpose {
            case .targets, .abandoned: break
            case .size(let read, _, _): reads.append(read)
            case .serve(let id, _, _): outputs.append(.serveEnded(id: id, .unavailable))
            }
            conversions[index].purpose = .abandoned
        }
        return reads
    }

    /// The little-endian 32-bit word at `offset` of `bytes`.
    private func word(_ bytes: Data, at offset: Int) -> UInt32 {
        bytes[bytes.startIndex + offset..<bytes.startIndex + offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: Reading and serving

    /// The flavors the vocabulary reads `holder` as, in its table's order: of each content, the first wire type with a
    /// target listed, from the first target listed.
    private func flavors(of holder: Holder) -> [Flavor] {
        setup.atoms.vocabulary.compactMap { content in
            content.lazy.compactMap { entry in
                entry.targets.first(where: holder.targets.contains).map { Flavor(mime: entry.mime, target: $0) }
            }.first
        }
    }

    /// Answers read `read` from what the selection holds, measuring a holding of plain text alone first; while who
    /// holds it is unresolved, it waits.
    private mutating func evaluate(read: Int, _ outputs: inout [Output]) {
        guard standing != .unresolved, resolution == nil else { return waiting.append(read) }
        switch standing {
        case .unresolved:
            waiting.append(read)
        case .publication:
            outputs.append(.readEnded(id: read, .ownPublication))
        case .nothing, .cleared:
            outputs.append(.readEnded(id: read, .holds(nil, [])))
        case .others(let holder):
            let flavors = flavors(of: holder)
            guard flavors.count == 1, flavors[0].mime == X11TypeVocabulary.plainText else {
                return outputs.append(.readEnded(id: read, .holds(holder, flavors)))
            }
            convert(flavors[0].target, time: holder.time, for: .size(read: read, holder, flavors), &outputs)
        }
    }

    private mutating func serve(
        _ id: Int, _ holder: Holder, _ target: X11Atom, _ ceiling: Int, _ outputs: inout [Output]
    ) {
        guard standing == .others(holder), resolution == nil, holder.targets.contains(target) else {
            return outputs.append(.serveEnded(id: id, .unavailable))
        }
        convert(target, time: holder.time, for: .serve(id: id, ceiling: ceiling, taken: 0), &outputs)
    }

    // MARK: Answering consumers

    private mutating func answer(_ request: X11SelectionRequest, _ outputs: inout [Output]) {
        let property = request.property == .none ? request.target : request.property
        guard request.selection == setup.atoms.clipboard, case .publication(let publication) = standing,
            publication.window == request.owner, let time = publication.time
        else { return refuse(request, &outputs) }
        if request.target == setup.atoms.targets {
            let targets = [setup.atoms.targets, setup.atoms.timestamp] + publication.offered.map(\.target)
            deliver(request, property: property, type: .atom, format: 32, words(targets.map(\.rawValue)), &outputs)
        } else if request.target == setup.atoms.timestamp {
            deliver(request, property: property, type: .integer, format: 32, words([time]), &outputs)
        } else if let offered = publication.offered.first(where: { $0.target == request.target }) {
            nextAnswer += 1
            answers.append(Answer(id: nextAnswer, publication: publication.id, request: request, property: property))
            outputs.append(
                .pull(
                    id: nextAnswer, publication: publication.id, item: offered.item,
                    representation: offered.representation))
        } else {
            refuse(request, &outputs)
        }
    }

    /// Pull `id` brought `bytes`: one property answers them when they fit, and `INCR` streams them when they do not,
    /// the requestor's deletions pacing it, so nothing of the answer waits on the pull's side once it has begun.
    private mutating func pulled(_ id: Int, _ bytes: Data?, _ outputs: inout [Output]) {
        guard let index = answers.firstIndex(where: { $0.id == id && !$0.isStreaming }) else { return }
        let answer = answers[index]
        guard standingPublication == answer.publication, let bytes else {
            answers.remove(at: index)
            return refuse(answer.request, &outputs)
        }
        guard bytes.count > answerLimit else {
            answers.remove(at: index)
            return deliver(
                answer.request, property: answer.property, type: answer.request.target, format: 8, bytes, &outputs)
        }
        let requestor = answer.request.requestor
        // Selected before the `INCR` property is written, so no deletion of it goes unheard.
        send(
            .selectInput(requestor, eventMask: Self.propertyChangeMask | Self.structureNotifyMask),
            .answer(requestor: requestor), &outputs)
        send(
            .changeProperty(
                requestor, property: answer.property, type: setup.atoms.incr, format: 32, append: false,
                data: words([UInt32(clamping: bytes.count)])),
            .answer(requestor: requestor), &outputs)
        notify(answer.request, property: answer.property, &outputs)
        answers[index].stage = .streaming(bytes, X11IncrementalChunks(total: bytes.count), next: 0)
    }

    /// The requestor `window` deleted `property`: the streaming answer into it sends its next chunk, or ends.
    private mutating func deleted(_ window: X11Window, _ property: X11Atom, _ outputs: inout [Output]) {
        guard
            let index = answers.firstIndex(where: {
                $0.isStreaming && $0.request.requestor == window && $0.property == property
            }),
            case .streaming(let bytes, let chunks, let next) = answers[index].stage
        else { return }
        let type = answers[index].request.target
        guard next < chunks.count else {
            answers.remove(at: index)
            send(
                .changeProperty(window, property: property, type: type, format: 8, append: false, data: Data()),
                .answer(requestor: window), &outputs)
            return finishClose(&outputs)
        }
        let range = chunks.range(next)
        let start = bytes.startIndex
        send(
            .changeProperty(
                window, property: property, type: type, format: 8, append: false,
                data: bytes[start + range.lowerBound..<start + range.upperBound]),
            .answer(requestor: window), &outputs)
        answers[index].stage = .streaming(bytes, chunks, next: next + 1)
    }

    /// The consumer that created `window` is gone: its answers streaming end.
    private mutating func dropStreams(to window: X11Window, _ outputs: inout [Output]) {
        answers.removeAll { $0.isStreaming && $0.request.requestor == window }
        finishClose(&outputs)
    }

    private mutating func deliver(
        _ request: X11SelectionRequest, property: X11Atom, type: X11Atom, format: UInt8, _ data: Data,
        _ outputs: inout [Output]
    ) {
        send(
            .changeProperty(
                request.requestor, property: property, type: type, format: format, append: false, data: data),
            .answer(requestor: request.requestor), &outputs)
        notify(request, property: property, &outputs)
    }

    private mutating func refuse(_ request: X11SelectionRequest, _ outputs: inout [Output]) {
        notify(request, property: .none, &outputs)
    }

    private mutating func notify(_ request: X11SelectionRequest, property: X11Atom, _ outputs: inout [Output]) {
        send(
            .sendSelectionNotify(
                requestor: request.requestor, time: request.time, selection: request.selection,
                target: request.target, property: property),
            .answer(requestor: request.requestor), &outputs)
    }

    private func words(_ values: [UInt32]) -> Data {
        Data(values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } })
    }
}
#endif
