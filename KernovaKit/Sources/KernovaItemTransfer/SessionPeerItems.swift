// It lands and serves through the item adapters, which only Darwin and Linux have here.
#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaFileTree
import KernovaLogging
import KernovaSynchronization
import KernovaWire

/// What a guest agent's session peer serves of the item features, over one item sink and one item source: DROP,
/// and CLIPBOARD and DRAG where the agent's OS builds them an owner. A feature with no owner is advertised absent
/// `NOT_IMPLEMENTED`. A runtime serves it when built with
/// ``KernovaAgentRuntime/PeerAgentRuntime/init(claim:state:power:logs:update:items:displayScale:dialer:scheduler:logger:handlers:)``.
public final class SessionPeerItems: Sendable {
    let adapters: ItemAdapters
    private let router: ItemFeatureRouter<Void>
    private let calls: PeerItemCalls

    /// Items landed and served through `fileSystem`, logged under `subsystem`.
    ///
    /// - Parameters:
    ///   - dropFolder: The absolute path of the folder a drop lands in, read as each drop arrives; nil when there
    ///     is none, which refuses the drop.
    ///   - dropLanded: Hears what each drop published, once the drop ends with at least one item landed.
    ///   - owners: CLIPBOARD's and DRAG's owners, each calling into the connection through the calls it is handed.
    public init<FileSystem: MutableTreeFileSystem>(
        fileSystem: FileSystem, subsystem: String, dropFolder: @escaping @Sendable () -> String?,
        dropLanded: @escaping @Sendable (LandedDrop) -> Void,
        owners: (PeerItemCalls) -> ItemFeatureOwners = { _ in ItemFeatureOwners() }
    ) {
        let sink = ItemSinkAdapter(fileSystem: fileSystem)
        let calls = PeerItemCalls(sink: sink)
        let built = owners(calls)
        let drop = DropReceiver(
            folder: dropFolder, calls: calls, logger: KernovaLogger(subsystem: subsystem, category: "Drop"),
            landed: dropLanded)
        let logger = KernovaLogger(subsystem: subsystem, category: "ItemSource")
        let router = ItemFeatureRouter<Void>(
            clipboard: built.clipboard, drop: drop.owner, drag: built.drag, logger: logger)
        adapters = ItemAdapters(
            source: ItemSourceAdapter(fileSystem: fileSystem, logger: logger) { router.content($0, $1, $2, $3) },
            sink: sink, features: router.features)
        self.router = router
        self.calls = calls
    }

    /// Hands `event` of the runtime's connection to the owner of its feature.
    func deliver(_ event: PeerEvent) {
        router.deliver(event)
    }

    /// Calls into `runtime`, the one serving these items.
    func bind(_ runtime: PeerAgentRuntime) {
        calls.bind(runtime)
    }
}

extension PeerAgentRuntime {
    /// A runtime whose adapters are `power`, `logs`, `update`, `displayScale` and, for a session peer, `items`, which
    /// hears each event of the connection after `handlers.event` does.
    public convenience init(
        claim: PeerClaim, state: PeerSessionState?, power: (any PowerAdapter)? = nil, logs: LogForwarding?,
        update: (any UpdateInstaller)?, items: SessionPeerItems?,
        displayScale: DisplayScaleSupport = .absent(.notImplemented, debugDetail: "no adapter registered"),
        dialer: any TransportDialer, scheduler: any RuntimeScheduler, logger: KernovaLogger, handlers: Handlers
    ) {
        var handlers = handlers
        if let items {
            let event = handlers.event
            handlers.event = { peerEvent in
                event(peerEvent)
                items.deliver(peerEvent)
            }
        }
        self.init(
            claim: claim, state: state,
            registry: PeerFeatureRegistry(
                power: power, logs: logs, update: update, items: items?.adapters, displayScale: displayScale),
            dialer: dialer, scheduler: scheduler, logger: logger, handlers: handlers)
        items?.bind(self)
    }
}

/// What one drop published: at least one item, every one of them in the folder the drop landed in.
public struct LandedDrop: Sendable {
    /// The absolute path of the folder the drop landed in.
    public let folder: String
    /// The name each item was published under, in offer order.
    public let names: [String]

    /// The absolute path of each item, in offer order.
    public var paths: [String] { names.map { folder + "/" + $0 } }
}

/// The owners of the item features a session peer serves besides DROP, which ``SessionPeerItems`` owns itself.
public struct ItemFeatureOwners: Sendable {
    /// CLIPBOARD's owner; none leaves it absent.
    let clipboard: ItemFeatureOwner<Void>?
    /// DRAG's owner; none leaves it absent.
    let drag: DragFeatureOwner<Void>?

    /// Owners for CLIPBOARD and DRAG.
    public init(clipboard: ItemFeatureOwner<Void>? = nil, drag: DragFeatureOwner<Void>? = nil) {
        self.clipboard = clipboard
        self.drag = drag
    }
}

/// A session peer's item calls into its connection to the host, for the owners of its item features: built
/// before the runtime they reach, which binds them as it is built, so nothing calls through them unbound.
public final class PeerItemCalls: Sendable {
    private let runtime = Locked<PeerAgentRuntime?>(nil)
    private let landing:
        @Sendable (Data, UInt32, UInt32, UInt64, ItemLanding, ByteBudget.Account?) throws(WireError) -> ItemPullOrder

    init<FileSystem: MutableTreeFileSystem>(sink: ItemSinkAdapter<FileSystem>) {
        landing = { token, item, representation, byteCeiling, landing, account throws(WireError) in
            try sink.order(
                token: token, item: item, representation: representation, byteCeiling: byteCeiling,
                landing: landing, account: account)
        }
    }

    func bind(_ runtime: PeerAgentRuntime) {
        self.runtime.withLock { $0 = runtime }
    }

    private var bound: PeerAgentRuntime? {
        let runtime = runtime.withLock { $0 }
        if runtime == nil { assertionFailure("an item call before the peer bound its runtime") }
        return runtime
    }

    /// ``PeerAgentRuntime/offerItems(_:feature:_:)``.
    public func offerItems(
        _ offer: ItemOffer, feature: FeatureID, _ completion: @escaping @Sendable (WireError?) -> Void
    ) {
        guard let runtime = bound else { return completion(WireError(.internal, debugDetail: "no runtime")) }
        runtime.offerItems(offer, feature: feature, completion)
    }

    /// ``PeerAgentRuntime/tellClipboardRefusal(_:_:)``.
    public func tellClipboardRefusal(
        _ refusal: ClipboardRefusalValue, _ completion: @escaping @Sendable (WireError?) -> Void
    ) {
        guard let runtime = bound else { return completion(WireError(.internal, debugDetail: "no runtime")) }
        runtime.tellClipboardRefusal(refusal, completion)
    }

    /// ``PeerAgentRuntime/withdrawOffer(_:code:)``.
    public func withdrawOffer(_ token: Data, code: ErrorCode = .cancelled) {
        bound?.withdrawOffer(token, code: code)
    }

    /// ``PeerAgentRuntime/releaseOffer(_:)``.
    public func releaseOffer(_ token: Data) {
        bound?.releaseOffer(token)
    }

    /// ``PeerAgentRuntime/refuseOffer(_:_:)``.
    public func refuseOffer(_ token: Data, _ error: WireError) {
        bound?.refuseOffer(token, error)
    }

    /// ``PeerAgentRuntime/pullItem(_:_:)``.
    public func pullItem(
        _ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
    ) {
        guard let runtime = bound else {
            return completion(.failure(WireError(.internal, debugDetail: "no runtime")))
        }
        runtime.pullItem(order, completion)
    }

    /// ``PeerAgentRuntime/cancelPull(_:)``.
    public func cancelPull(_ id: ItemPullID) {
        bound?.cancelPull(id)
    }

    /// ``PeerAgentRuntime/readItem(_:item:_:)``.
    public func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
        guard let runtime = bound else { return completion(nil) }
        runtime.readItem(token, item: item, completion)
    }

    /// ``PeerAgentRuntime/answerDragTake(_:_:)``.
    public func answerDragTake(_ id: DragTakeID, _ answer: DragTakeAnswer) {
        bound?.answerDragTake(id, answer)
    }

    /// ``PeerAgentRuntime/reportAvailability(_:)``.
    public func report(_ entry: ItemFeatureEntry) {
        bound?.reportAvailability(entry)
    }

    /// The pull the peer's item sink lands, as
    /// ``ItemSinkAdapter/order(token:item:representation:byteCeiling:landing:account:)`` builds it.
    public func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        account: ByteBudget.Account? = nil
    ) throws(WireError) -> ItemPullOrder {
        try self.landing(token, item, representation, byteCeiling, landing, account)
    }
}
#endif
