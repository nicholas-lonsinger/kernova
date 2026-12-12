#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaSynchronization
import KernovaWire

/// Reads every one of an offer's `count` items at once through `read`, which asks for one item and answers it,
/// then hands `done` them all in offer order, or nil once any is not held; `done` runs on whichever thread
/// answered last.
public func readOfferedItems(
    count: Int, _ read: (UInt32, @escaping @Sendable (OfferedItem?) -> Void) -> Void,
    done: @escaping @Sendable ([OfferedItem]?) -> Void
) {
    guard count > 0 else { return done([]) }
    let state = Locked((items: [OfferedItem?](repeating: nil, count: count), left: count))
    for index in 0..<count {
        read(UInt32(index)) { item in
            let read = state.withLock { state -> [OfferedItem?]? in
                state.items[index] = item
                state.left -= 1
                return state.left == 0 ? state.items : nil
            }
            guard let read else { return }
            let held = read.compactMap { $0 }
            done(held.count == count ? held : nil)
        }
    }
}

/// One item pull: the connection it runs on and its stream, on either side.
public struct ItemPullID: Hashable, Sendable {
    /// The connection the pull belongs to.
    public var generation: ConnectionGeneration
    /// The pull's stream.
    public var stream: StreamID

    /// Creates a pull id.
    public init(generation: ConnectionGeneration, stream: StreamID) {
        self.generation = generation
        self.stream = stream
    }
}

/// An item set as an offer stream carries it. An offer is refused `INTERNAL` unless its token is 16 bytes no
/// open offer of this side holds and its every representation is named as `Representation.name` requires.
public struct ItemOffer: Sendable, Equatable {
    /// The 16 bytes naming the offer, which a pull quotes.
    public var token: Data
    /// The receiver keeps the content out of history and logs.
    public var concealed: Bool
    /// The items, in the order they are sent.
    public var items: [OfferedItem]
    /// A peer's CLIPBOARD offer: the token of the host's request it answers (``ItemTransferEvent/offerRequested(token:)``),
    /// empty when none (`ItemSetHeader.request`). Empty on every other offer.
    public var request: Data

    /// Creates an offer.
    public init(token: Data, concealed: Bool = false, items: [OfferedItem], request: Data = Data()) {
        self.token = token
        self.concealed = concealed
        self.items = items
        self.request = request
    }
}

/// An item-set offer's header: what the far side's OPEN announced.
public struct ItemSetHeaderValue: Sendable, Equatable {
    /// The feature whose offer kind the OPEN named.
    public var feature: FeatureID
    /// The 16 bytes naming the offer, which a pull quotes.
    public var token: Data
    /// The receiver keeps the content out of history and logs.
    public var concealed: Bool
    /// The items the offer sends.
    public var count: Int
    /// ``ItemOffer/request``, as the OPEN carried it.
    public var request: Data

    /// A header announcing `count` items of `feature`'s offer `token`.
    public init(feature: FeatureID, token: Data, concealed: Bool, count: Int, request: Data = Data()) {
        self.feature = feature
        self.token = token
        self.concealed = concealed
        self.count = count
        self.request = request
    }

    init(_ header: Kernova_V2_ItemSetHeader, feature: FeatureID) {
        self.init(
            feature: feature, token: header.token, concealed: header.concealed, count: Int(header.count),
            request: header.request)
    }
}

/// Whose offer an event is about: this side's or the far side's. Their tokens are separate namespaces.
public enum ItemOfferOrigin: Sendable, Equatable {
    /// This side offered it.
    case local
    /// The far side offered it.
    case remote
}

/// One pull of a representation of the far side's offer, where its sink lands it, and the budget the landing
/// draws on. The sink builds it, since what the request accepts — the decmpfs types above all — is what that
/// landing's volume reads back; nothing else can pair a request with a landing.
public struct ItemPullOrder: Sendable, Equatable {
    /// What the pull asks the far side for.
    public let request: PullRequest
    /// Where the sink lands it.
    public let landing: ItemLanding
    /// The budget the sink charges each landed entry's bytes to, shared with the owner's other pulls; nil
    /// when the request's byte ceiling is the only bound.
    public let budget: ByteBudget?
    /// What hears a staged FILE's own file as it lands, and what its entry is held to; nil when the owner waits
    /// for the pull's end.
    public let arrival: ItemArrival?

    /// Pairs `request` with `landing`, which the caller has made it accept, charging what lands to `budget` and
    /// handing the file over as it lands to `arrival`.
    package init(_ request: PullRequest, landing: ItemLanding, budget: ByteBudget? = nil, arrival: ItemArrival? = nil) {
        self.request = request
        self.landing = landing
        self.budget = budget
        self.arrival = arrival
    }

    /// This order, its FILE handed to `arrival` as it lands: it asks for no decmpfs storage, so the sink writes the
    /// file's own bytes as they arrive.
    public func handingOver(to arrival: ItemArrival) -> ItemPullOrder {
        var request = request
        request.decmpfsTypes = []
        return ItemPullOrder(request, landing: landing, budget: budget, arrival: arrival)
    }
}

/// A staged FILE pull's own file, handed to its owner as it lands. The sink holds the pull's root entry to ``size``,
/// and to ``version`` when one is given, refusing any other `ITEM_CHANGED`; it then hands over the file, and after
/// every bytes it lands, how far the file reads. The pull's end arrives as every pull's does, after them.
public final class ItemArrival: Sendable, Equatable {
    /// The data's logical size the root entry must declare.
    public let size: UInt64
    /// The modification time the root entry must declare, as `EntryHeader.modification_time` reads, unset as its
    /// default: the version an earlier pull of the same file admitted. Nil when none did.
    public let version: Kernova_V2_Timespec?
    private let began: @Sendable (any ItemArrivingFile, Kernova_V2_Timespec) -> Void
    private let advanced: @Sendable (UInt64) -> Void

    /// An arrival held to `size` and `version`, handing the file and the modification time its entry declares to
    /// `began`, then each count of the bytes it reads through to `advanced`, on the pull's own queue.
    public init(
        size: UInt64, version: Kernova_V2_Timespec?,
        began: @escaping @Sendable (any ItemArrivingFile, Kernova_V2_Timespec) -> Void,
        advanced: @escaping @Sendable (UInt64) -> Void
    ) {
        self.size = size
        self.version = version
        self.began = began
        self.advanced = advanced
    }

    /// The sink created the file and admitted its entry, declaring `modificationTime`: `file`, which the arrival's
    /// owner closes.
    public func fileBegan(_ file: any ItemArrivingFile, modificationTime: Kernova_V2_Timespec) {
        began(file, modificationTime)
    }

    /// Every byte of the file below `readable` reads as it landed.
    public func fileAdvanced(readable: UInt64) {
        advanced(readable)
    }

    public static func == (lhs: ItemArrival, rhs: ItemArrival) -> Bool { lhs === rhs }
}

/// A file being landed, opened to read what of it has landed.
public protocol ItemArrivingFile: Sendable {
    /// Reads up to `buffer.count` bytes at `offset` into `buffer`: how many, 0 at the file's end, nil when the read
    /// failed.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int?
    /// Closes it; nothing reads it after.
    func close()
}

/// Where the pulling side's sink lands a pull: its owner's choice, which the core hands the sink in `.begin`
/// without reading it.
public enum ItemLanding: Sendable, Equatable {
    /// An INLINE representation's bytes, held in memory and published as `LandedItem.inline`: for content that
    /// must reach no disk, since a file in staging persists until it is reclaimed.
    case memory
    /// Any representation as one entry — an INLINE one as a file of its bytes — in the directory at the
    /// absolute path `directory`, wherever its symlinks lead, under the name `name` chooses.
    case staged(directory: String, name: ItemLandingName)
    /// Any representation as one entry created at exactly the absolute path `path`, which nothing may have yet,
    /// and written beneath it: nothing beside it is opened or created, so a sink allowed only that one path — a
    /// file promise's destination in a sandboxed app — lands it. It is published as the path's last component.
    case exactPath(String)

    /// Whether this landing takes a representation of `storage`.
    func takes(_ storage: Representation.Storage) -> Bool {
        switch self {
        case .memory: storage == .inline
        case .staged, .exactPath: true
        }
    }
}

/// The name a representation lands under: one path component, as the volume's raw bytes.
public enum ItemLandingName: Sendable, Equatable {
    /// Exactly this name; the publish fails `EEXIST` when anything has it.
    case exactly(Data)
    /// This name, or when anything has it, the first free one in Finder's Keep Both form (`name 2.ext`).
    case keepingBoth(Data)
}

/// What a pull's sink published.
public enum LandedItem: Sendable, Equatable {
    /// An INLINE representation's bytes, landed in memory.
    case inline(Data)
    /// The representation, under this name in its landing's directory.
    case named(Data)
}

/// How one pull this side opened ended.
public enum ItemPullResult: Sendable, Equatable {
    /// The sink published the container, as this.
    case landed(LandedItem)
    /// Nothing landed: the sink refused the container, or could not publish it.
    case failed(WireError)
    /// Nothing landed: the stream closed before the sink verified the container.
    case closed(StreamClosure)

    /// The error a pull that landed nothing ended with, nil for one that landed: a stream reset's own, and
    /// `CANCELLED` for a stream its connection's end, or an END before the sink verified, closed.
    public var error: WireError? {
        switch self {
        case .landed: nil
        case .failed(let error), .closed(.resetByPeer(let error)), .closed(.resetLocally(let error)): error
        case .closed(let closure): WireError(.cancelled, debugDetail: "the pull's stream closed: \(closure)")
        }
    }
}

/// How one pull this side served ended.
public enum ItemServeResult: Sendable, Equatable {
    /// The puller's `PullOutcome` says its sink published the container.
    case landed
    /// The puller's `PullOutcome` says nothing landed.
    case failed(WireError)
    /// The stream closed without the puller's `PullOutcome`.
    case closed(StreamClosure)
}

/// What the serving side asks of its item source: one container per pull, a read at a time.
public enum ItemSourceEffect: Sendable, Equatable {
    /// Start a container of `representation` of an offer of `FeatureID`'s, held to `request`'s limits.
    case serve(ItemPullID, FeatureID, PullRequest, Representation)
    /// Produce 1 … `maxBytes` more bytes of the container, or report it finished.
    case read(ItemPullID, maxBytes: Int)
    /// The pull ended; drop whatever it holds. The pull's last effect.
    case release(ItemPullID)
}

/// How far one served pull's container has been read for sending, in logical bytes — the unit of
/// ``ItemLandingProgress``. Both figures are cumulative and only grow.
public struct ItemServeProgress: Sendable, Equatable {
    /// The bytes the entries read so far carried.
    public var read: UInt64
    /// The bytes the entries read so far declare their chunks carry, data and resource fork: what ``read``
    /// reaches once each has all its bytes.
    public var declared: UInt64

    /// `read` bytes of the `declared` so far.
    public init(read: UInt64, declared: UInt64) {
        self.read = read
        self.declared = declared
    }

    /// Nothing read or declared: where every serve starts.
    public static let none = ItemServeProgress(read: 0, declared: 0)
}

/// The item source's answer to the outstanding `.read`.
public enum ItemSourceInput: Sendable, Equatable {
    /// The container's next bytes: 1 … `maxBytes` of them, and how far it has been read with them.
    case bytes(ItemPullID, Data, ItemServeProgress)
    /// The container has no more bytes.
    case finished(ItemPullID)
    /// The source cannot produce the container: `TOO_LARGE` past the byte ceiling,
    /// `ITEM_REPRESENTATION_UNAVAILABLE`, `READ_FAILED`, …
    case failed(ItemPullID, WireError)
}

/// What the pulling side asks of its item sink, which feeds a container decoder and stages what it
/// decodes. Each pull's sink hears `.begin`, then `.bytes` and at most one `.finish`, and last exactly one
/// of `.commit` and `.abort`, each of which it answers: only the core decides that a pull is published.
public enum ItemSinkEffect: Sendable, Equatable {
    /// A container of `representation`, held to the order's request's limits, is coming, to land as its
    /// landing says.
    case begin(ItemPullID, ItemPullOrder, Representation)
    /// The container's next bytes: feed them, then report `.consumed`.
    case bytes(ItemPullID, Data)
    /// Every byte arrived: finish the decoder, then report `.consumed` of no bytes with what the finish landed,
    /// and `.verified`; or report `.refused`.
    case finish(ItemPullID)
    /// Publish what the pull staged, then report `.published` or `.publishFailed`; a failed publish leaves
    /// nothing. The pull's last effect: nothing withdraws it.
    case commit(ItemPullID)
    /// Remove whatever the pull landed, then report `.aborted`. The pull's last effect.
    case abort(ItemPullID)
}

/// How far one pull's landing has come, in logical bytes — the unit of the container's `EndRecord.bytes`,
/// after decompression. Both figures are cumulative and only grow.
public struct ItemLandingProgress: Sendable, Equatable {
    /// The bytes landed so far.
    public var landed: UInt64
    /// The bytes the entries admitted so far declare their chunks carry, data and resource fork: what ``landed``
    /// reaches once each has all its bytes.
    public var declared: UInt64

    /// `landed` bytes of the `declared` so far.
    public init(landed: UInt64, declared: UInt64) {
        self.landed = landed
        self.declared = declared
    }

    /// Nothing landed or declared: where every pull starts.
    public static let none = ItemLandingProgress(landed: 0, declared: 0)
}

/// The item sink's reports.
public enum ItemSinkInput: Sendable, Equatable {
    /// It is done with this many delivered bytes, and has landed the pull this far.
    case consumed(ItemPullID, Int, ItemLandingProgress)
    /// After `.finish`, the decoder finished and the tree is staged.
    case verified(ItemPullID)
    /// It refused the container: `ITEM_CONTAINER_MALFORMED`, `TOO_LARGE`, `ITEM_UNPACK_REFUSED`, …
    case refused(ItemPullID, WireError)
    /// After `.commit`, it published the pull as this.
    case published(ItemPullID, LandedItem)
    /// After `.commit`, it could not publish the pull, and holds nothing of it.
    case publishFailed(ItemPullID, WireError)
    /// After `.abort`, it holds nothing of the pull: what it landed is removed.
    case aborted(ItemPullID)
}

/// What the item-transfer machine tells its owner.
public enum ItemTransferEvent: Sendable, Equatable {
    /// The far side's offer arrived whole; `ItemCommand.read` decodes each item when asked.
    case offerReceived(ItemSetHeaderValue)
    /// An offer of `FeatureID`'s is no longer valid. Once per offer.
    case offerEnded(FeatureID, ItemOfferOrigin, token: Data, StreamClosure)
    /// A peer: the host asks this side to offer its clipboard (`CLIPBOARD_OFFER_REQUEST`), by a request of
    /// `token` that is no offer: nothing pulls or reads it, and no clipboard offer withdraws it. This side
    /// answers once, by offering its clipboard naming `token` in ``ItemOffer/request`` and then releasing the
    /// request, or by refusing it with why it offers nothing.
    case offerRequested(token: Data)
    /// A request that the peer offer its clipboard ended: the host's own (`.local`), as
    /// ``ItemCommand/requestClipboardOffer(_:token:)`` says, or the host's to this side (`.remote`). Once per
    /// request.
    case requestEnded(ItemOfferOrigin, token: Data, StreamClosure)
    /// The host: the peer tells this side what its clipboard did not do (`CLIPBOARD_REFUSAL`), told from the peer's
    /// side.
    case clipboardRefused(ClipboardRefusalValue)
    /// A pull this side opened, of an offer of `FeatureID`'s, landed further: its sink's latest report, at each
    /// change, before its `.pullEnded`.
    case pullAdvanced(FeatureID, ItemPullID, ItemLandingProgress)
    /// A pull this side opened, of an offer of `FeatureID`'s, ended. Once per pull `pull` returned, following
    /// its sink's answer to its `.commit` or `.abort`, so the sink holds nothing of it but what it published;
    /// it may follow the connection's `.closed`.
    case pullEnded(FeatureID, ItemPullID, ItemPullResult)
    /// A pull this side serves, of the item `PullRequest` names of an offer of `FeatureID`'s, was read further
    /// for sending: its source's latest report, at each change, before its `.serveEnded`.
    case serveAdvanced(FeatureID, ItemPullID, PullRequest, ItemServeProgress)
    /// A pull this side served, of the item `PullRequest` names of an offer of `FeatureID`'s, ended. Once per
    /// `.serve`.
    case serveEnded(FeatureID, ItemPullID, PullRequest, ItemServeResult)

    /// The feature of the offer or request this event is about.
    public var feature: FeatureID {
        switch self {
        case .offerReceived(let header): header.feature
        case .offerRequested, .requestEnded, .clipboardRefused: .clipboard
        case .offerEnded(let feature, _, _, _), .pullAdvanced(let feature, _, _), .pullEnded(let feature, _, _),
            .serveAdvanced(let feature, _, _, _), .serveEnded(let feature, _, _, _):
            feature
        }
    }
}

/// One output of the item-transfer machine, in the order it emitted them. An endpoint hands the source
/// and sink effects out as its effects and the events as its events.
package enum ItemTransferOutput: Sendable, Equatable {
    /// For the item source.
    case source(ItemSourceEffect)
    /// For the item sink.
    case sink(ItemSinkEffect)
    /// For the owner.
    case event(ItemTransferEvent)
    /// The answer to the owner's pull command `ItemRequestID`.
    case reply(ItemRequestID, ItemReply)
}

/// One input to the item-transfer machine.
public enum ItemTransferInput: Sendable, Equatable {
    /// The item source's answer.
    case source(ItemSourceInput)
    /// The item sink's report.
    case sink(ItemSinkInput)
}

/// ITEM_TRANSFER on one connection: the offer registry, and the pull server and
/// client over it. A pull is valid only while the offer it names is open, so
/// after every change to the registry the server resets the pulls of offers it
/// no longer holds that it has not sent whole, and the client those it has not
/// committed, before any later input can commit one. Nothing withdraws a commit.
struct ItemTransfer: Sendable {
    private let availability: Availability<NoParams>
    private let generation: ConnectionGeneration
    package private(set) var offers = ItemOfferRegistry()
    private var server = ItemPullServer()
    private var client = ItemPullClient()
    private var outbox: [ItemTransferOutput] = []
    private var diagnostics: [Diagnostic] = []

    /// A machine for one connection, advertising `availability`.
    init(availability: Availability<NoParams>, generation: ConnectionGeneration) {
        self.availability = availability
        self.generation = generation
    }

    /// The `ItemTransferCapability` advert, or this build's absence.
    var localAdvert: LocalAdvert {
        FeatureDescriptor.itemTransfer.advert(Availability(availability) { _ in Data() })
    }

    mutating func takeOutputs() -> (outputs: [ItemTransferOutput], diagnostics: [Diagnostic]) {
        defer {
            outbox.removeAll()
            diagnostics.removeAll()
        }
        return (outbox, diagnostics)
    }

    /// Handles an event on a pull stream.
    mutating func handle(_ event: FeatureEvent, connection: inout Connection) {
        switch event {
        case .opened(let stream, .pullRequest(let request)):
            server.opened(
                ItemPullID(generation: generation, stream: stream), request, offers: offers, connection: &connection,
                outbox: &outbox)
        case .data(let stream, let bytes):
            client.data(stream, bytes, outbox: &outbox)
        case .remoteEnded(let stream, _):
            // A server's pull completes at its close; the connection refuses an early END.
            client.remoteEnded(stream, outbox: &outbox)
        case .writable(let stream):
            server.serve(stream, connection: &connection, outbox: &outbox)
        case .streamClosed(let stream, let closure):
            server.closed(stream, closure, outbox: &outbox)
            client.closed(stream, closure, outbox: &outbox)
        case .slotFreed, .usabilityChanged, .policyChanged:
            client.admitWaiting(offers: offers, generation: generation, connection: &connection, outbox: &outbox)
        case .sessionEstablished, .opened, .message, .deadline:
            break
        }
    }

    /// Hands the owner `event`, in order with every other output: an event of a feature's own stream kind, which
    /// this machine does not serve.
    mutating func emit(_ event: ItemTransferEvent) {
        outbox.append(.event(event))
    }

    /// Handles an event on an item-set offer stream, whichever feature's kind it is.
    package mutating func handleOffer(_ event: FeatureEvent, connection: inout Connection) {
        offers.handle(event, connection: &connection, events: &outbox)
        server.offersChanged(offers, connection: &connection)
        client.offersChanged(offers, connection: &connection, outbox: &outbox)
    }

    /// Gives this side's DRAG offer of `token` its drag's `items`; false when it has no whole, empty one.
    mutating func carryLocal(_ token: Data, items: [OfferedItem]) -> Bool {
        offers.carryLocal(token, items: items)
    }

    /// Gives the far side's whole, unlisted DRAG offer of `token` the `count` items its take lists, within a
    /// budget of `limit`; nil when it did, or why not.
    mutating func reserveCarried(_ token: Data, count: Int, limit: Int) -> WireError? {
        offers.reserveCarried(token, count: count, limit: limit)
    }

    /// Holds `message`, one encoded Item, as the next item the take of the far side's DRAG offer of `token`
    /// lists, reserving what `judge` answers beyond its bytes within a budget of `limit`; nil when it did, or why
    /// not.
    mutating func appendCarried(
        _ token: Data, _ message: Data, limit: Int, reserving judge: (OfferedItem) -> Int?
    ) -> WireError? {
        offers.appendCarried(token, message, limit: limit, reserving: judge)
    }

    /// Opens an offer of `offer` on a stream of `kind`, an item-set offer kind this role opens; nil when sent,
    /// or why not.
    mutating func offer(_ offer: ItemOffer, kind: StreamKind, connection: inout Connection) -> WireError? {
        offers.offer(offer, kind: kind, connection: &connection)
    }

    /// Host: asks the peer to offer its clipboard, by a request of `token`; nil when sent, or why not.
    mutating func requestClipboardOffer(_ token: Data, connection: inout Connection) -> WireError? {
        offers.request(token, connection: &connection)
    }

    /// Withdraws this side's offer or request of `token`, resetting it with `code`.
    mutating func withdraw(_ token: Data, code: ErrorCode = .cancelled, connection: inout Connection) {
        offers.withdraw(token, code: code, connection: &connection)
    }

    /// Releases the far side's offer or request of `token`: this side pulls nothing more of it, or has answered
    /// it. Once the offer is whole the release is END.
    mutating func release(_ token: Data, connection: inout Connection) {
        offers.release(token, connection: &connection)
    }

    /// Refuses the far side's offer or request of `token` with `error`: this side pulls nothing of it, or
    /// offers nothing for it, and says why.
    mutating func refuse(_ token: Data, _ error: WireError, connection: inout Connection) {
        offers.refuse(token, error, connection: &connection)
    }

    /// Pulls one representation of the far side's open offer, as `order` says, answering `request` with
    /// `.pulled` once the pull opens or cannot: at once, or when a stream slot frees for it.
    mutating func pull(_ request: ItemRequestID, _ order: ItemPullOrder, connection: inout Connection) {
        client.pull(
            request, order, offers: offers, generation: generation, connection: &connection, outbox: &outbox)
    }

    /// Whether a pull this side opened awaits its sink's answer to its `.commit` or `.abort`: its `.pullEnded`
    /// is still owed, though its connection may have finished.
    var hasLandingsInFlight: Bool { client.hasLandingsInFlight }

    /// Cancels a pull this side opened.
    mutating func cancel(_ id: ItemPullID, connection: inout Connection) {
        guard id.generation == generation else { return }
        client.cancel(id.stream, connection: &connection)
    }

    /// Handles the source's answer or the sink's report.
    mutating func handle(input: ItemTransferInput, connection: inout Connection) {
        switch input {
        case .source(let input):
            server.handle(
                input, generation: generation, connection: &connection, outbox: &outbox, diagnostics: &diagnostics)
        case .sink(let input):
            client.handle(
                input, generation: generation, connection: &connection, outbox: &outbox, diagnostics: &diagnostics)
        }
    }
}
