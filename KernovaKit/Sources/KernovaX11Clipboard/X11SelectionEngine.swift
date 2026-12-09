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
        case bytes(Data)
        /// The holder no longer holds the selection, or refused the target.
        case unavailable
        /// The owner answered in a way this client does not read: `INCR`, or more than one request carries.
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
        case serve(id: Int, Holder, target: X11Atom)
        /// Pull `id` (``Output/pull(id:publication:item:representation:)``) got `bytes`, or nil when it failed.
        case pulled(id: Int, Data?)
        /// Refuses every consumer waiting on a pull, gives the selection up, retracting the publication standing,
        /// and asks for ``Output/closed`` once the server has taken that and every request given before.
        case close
    }

    public enum Output: Hashable, Sendable {
        case request(X11Request)
        /// Publication `id` no longer stands.
        case released(Int)
        /// Another client's change replaced what the selection held: the generation moved.
        case replaced
        case readEnded(id: Int, Reading)
        case serveEnded(id: Int, Served)
        /// A consumer asked for the representation `representation` of the far side's item `item`, which publication
        /// `publication` offers: its bytes come back as ``Input/pulled(id:_:)``.
        case pull(id: Int, publication: Int, item: Int, representation: Int)
        /// A consumer's ask was refused because its bytes are more than `limitBytes`, the most one request carries.
        case askRefused(limitBytes: Int)
        /// The server has taken every request given before ``Input/close``, and its retraction.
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

    /// A conversion into a window of its own, which is destroyed only once its owner is done with it: when the owner
    /// refused, or answered with anything but `INCR`. A window answered with `INCR` is kept: its owner writes into it
    /// once its property is deleted, as destroying the window would.
    private struct Conversion: Hashable {
        let requestor: X11Window
        var purpose: Purpose
        /// Its owner answered: what it wrote is its answer, whatever has changed since.
        var answered = false

        enum Purpose: Hashable {
            case targets(Resolution)
            /// Measures `holder`'s only flavor, plain text, for read `read`.
            case size(read: Int, Holder, [Flavor])
            case serve(id: Int)
            /// Its read or serve ended before the owner answered; the answer is discarded unread.
            case abandoned
        }
    }

    /// A consumer's request waiting for its pull.
    private struct Answer: Hashable {
        let id: Int
        let publication: Int
        let request: X11SelectionRequest
        let property: X11Atom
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
            /// A `ChangeProperty` or `SendEvent` answering a consumer, whose error is the consumer having gone.
            case answer
        }

        var expectsReply: Bool {
            if case .answer = purpose { false } else { true }
        }
    }

    private static let ownerChangeMask: UInt32 = 0b111
    private static let propertyChangeMask: UInt32 = 0x0040_0000
    /// A `ChangeProperty`'s fixed bytes with the extended length: what one request carries beside its data.
    private static let changePropertyOverhead = 28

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
    /// ``Input/close`` came: the barrier follows the last own write.
    private var closing = false

    /// An engine over the connection `setup` describes.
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

    /// The most bytes one flavor can be answered with.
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
        case .serve(let id, let holder, let target): serve(id, holder, target, &outputs)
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
                outputs.append(.closed)
            case .answer, nil:
                fail("a reply to request \(sequence), which awaits none", &outputs)
            }
        case .error(let error):
            let sequence = unwrap(error.sequence)
            settle(through: sequence)
            guard take(sequence) == .answer else {
                return fail(
                    "error \(error.code) for request \(error.majorOpcode).\(error.minorOpcode) on \(error.value)",
                    &outputs)
            }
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
                timed(window, time, &outputs)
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
        if closing { send(.getSelectionOwner(setup.atoms.clipboard), .barrier, &outputs) }
    }

    /// Refuses every consumer waiting on a pull and retracts the publication standing, then sends the barrier behind
    /// every request so far, or behind the retraction once its timestamp comes.
    private mutating func close(_ outputs: inout [Output]) {
        closing = true
        for answer in answers { refuse(answer.request, &outputs) }
        answers = []
        if let id = standingPublication { retract(id, &outputs) }
        if pendingWrite == nil { send(.getSelectionOwner(setup.atoms.clipboard), .barrier, &outputs) }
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

    private mutating func convert(
        _ target: X11Atom, time: UInt32, for purpose: Conversion.Purpose, _ outputs: inout [Output]
    ) {
        guard let requestor = allocate(&outputs) else { return }
        conversions.append(Conversion(requestor: requestor, purpose: purpose))
        send(.createWindow(requestor, parent: setup.root, eventMask: 0), nil, &outputs)
        send(
            .convertSelection(
                requestor: requestor, selection: setup.atoms.clipboard, target: target, property: setup.atoms.property,
                time: time),
            nil, &outputs)
    }

    /// The owner answered the conversion into `requestor`, writing `property`, or None when it refused.
    private mutating func converted(_ requestor: X11Window, _ property: X11Atom, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.requestor == requestor }) else { return }
        let conversion = conversions[index]
        guard property != .none else {
            conversions.remove(at: index)
            destroy(requestor, &outputs)
            switch conversion.purpose {
            case .targets(let resolution) where self.resolution == resolution:
                resolved(resolution, targets: [], &outputs)
            case .targets: break
            case .size(let read, let holder, _): outputs.append(.readEnded(id: read, .holds(holder, [])))
            case .serve(let id): outputs.append(.serveEnded(id: id, .unavailable))
            case .abandoned: break
            }
            return
        }
        conversions[index].answered = true
        let longLength: UInt32
        switch conversion.purpose {
        case .targets, .serve: longLength = UInt32(clamping: setup.maximumRequestBytes / 4)
        case .size, .abandoned: longLength = 0
        }
        // Never deleted: deleting an `INCR` property starts its transfer.
        send(
            .getProperty(requestor, property: property, delete: false, longLength: longLength),
            .property(requestor: requestor), &outputs)
    }

    /// The property the conversion into `requestor` wrote.
    private mutating func read(_ value: X11PropertyValue, of requestor: X11Window, _ outputs: inout [Output]) {
        guard let index = conversions.firstIndex(where: { $0.requestor == requestor }) else { return }
        let conversion = conversions.remove(at: index)
        if value.type != setup.atoms.incr { destroy(requestor, &outputs) }
        switch conversion.purpose {
        case .targets(let resolution):
            guard self.resolution == resolution else { return }
            let targets =
                value.format == 32 && value.type != setup.atoms.incr
                ? stride(from: 0, to: value.value.count - 3, by: 4).map { offset in
                    X11Atom(
                        value.value[value.value.startIndex + offset..<value.value.startIndex + offset + 4]
                            .reversed().reduce(0) { $0 << 8 | UInt32($1) })
                } : []
            resolved(resolution, targets: targets, &outputs)
        case .size(let read, let holder, let flavors):
            guard standing == .others(holder), resolution == nil else { return evaluate(read: read, &outputs) }
            outputs.append(.readEnded(id: read, .holds(holder, value.bytesAfter == 0 ? [] : flavors)))
        case .serve(let id):
            let served: Served =
                value.type == setup.atoms.incr || value.bytesAfter > 0 ? .readFailed : .bytes(value.value)
            outputs.append(.serveEnded(id: id, served))
        case .abandoned:
            break
        }
    }

    /// Ends every read and serve whose conversion the owner has not answered, an owner change or an own write having
    /// made what it asks for stale: a serve fails, and each read returned is to be answered again from what the
    /// selection holds. The conversion's window stays until its owner answers: an X11 client answering into a window
    /// that is gone is sent an error Xlib's default handler exits on.
    private mutating func abandonConversions(_ outputs: inout [Output]) -> [Int] {
        var reads: [Int] = []
        for index in conversions.indices where !conversions[index].answered {
            switch conversions[index].purpose {
            case .targets, .abandoned: break
            case .size(let read, _, _): reads.append(read)
            case .serve(let id): outputs.append(.serveEnded(id: id, .unavailable))
            }
            conversions[index].purpose = .abandoned
        }
        return reads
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

    private mutating func serve(_ id: Int, _ holder: Holder, _ target: X11Atom, _ outputs: inout [Output]) {
        guard standing == .others(holder), resolution == nil, holder.targets.contains(target) else {
            return outputs.append(.serveEnded(id: id, .unavailable))
        }
        convert(target, time: holder.time, for: .serve(id: id), &outputs)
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

    private mutating func pulled(_ id: Int, _ bytes: Data?, _ outputs: inout [Output]) {
        guard let index = answers.firstIndex(where: { $0.id == id }) else { return }
        let answer = answers.remove(at: index)
        guard standingPublication == answer.publication, let bytes else { return refuse(answer.request, &outputs) }
        guard bytes.count <= answerLimit else {
            refuse(answer.request, &outputs)
            return outputs.append(.askRefused(limitBytes: answerLimit))
        }
        deliver(answer.request, property: answer.property, type: answer.request.target, format: 8, bytes, &outputs)
    }

    private mutating func deliver(
        _ request: X11SelectionRequest, property: X11Atom, type: X11Atom, format: UInt8, _ data: Data,
        _ outputs: inout [Output]
    ) {
        send(
            .changeProperty(
                request.requestor, property: property, type: type, format: format, append: false, data: data),
            .answer, &outputs)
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
            .answer, &outputs)
    }

    private func words(_ values: [UInt32]) -> Data {
        Data(values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } })
    }
}
#endif
