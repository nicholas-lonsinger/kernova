#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// What a side serves of item transfer and the features that offer items over it.
public struct ItemFeatureAvailability: Sendable, Equatable {
    /// ITEM_TRANSFER: whether this side pulls and serves offered items; available only where item adapters
    /// serve them.
    public var itemTransfer: Availability<NoParams>
    /// CLIPBOARD, with its encoded `ClipboardCapability`.
    var clipboard: Availability<Data>
    /// DROP, with its encoded `DropCapability`.
    var drop: Availability<Data>
    /// DRAG, with its encoded `DragCapability`.
    var drag: Availability<Data>

    /// Every item feature absent `NOT_IMPLEMENTED`.
    public static let notImplemented = ItemFeatureAvailability(
        itemTransfer: .absent(.notImplemented, debugDetail: ""), clipboard: .absent(.notImplemented, debugDetail: ""),
        drop: .absent(.notImplemented, debugDetail: ""), drag: .absent(.notImplemented, debugDetail: ""))

    /// Creates an availability.
    public init(
        itemTransfer: Availability<NoParams>, clipboard: Availability<Data>, drop: Availability<Data>,
        drag: Availability<Data>
    ) {
        self.itemTransfer = itemTransfer
        self.clipboard = clipboard
        self.drop = drop
        self.drag = drag
    }

    /// The features that offer items over ITEM_TRANSFER, each one of this availability's entries.
    public static let offering: Set<FeatureID> = [.clipboard, .drop, .drag]

    /// The entry of `feature`, one of `offering`; nil for any other feature, and setting one changes nothing.
    public subscript(offering feature: FeatureID) -> Availability<Data>? {
        get {
            switch feature {
            case .clipboard: clipboard
            case .drop: drop
            case .drag: drag
            default: nil
            }
        }
        set {
            guard let newValue else { return }
            switch feature {
            case .clipboard: clipboard = newValue
            case .drop: drop = newValue
            case .drag: drag = newValue
            default: break
            }
        }
    }

    /// What `role` advertises of this: a system peer serves no feature that offers items, which needs a GUI
    /// session (TN2083: a daemon cannot use the window server), so it advertises CLIPBOARD, DROP and DRAG
    /// absent `NOT_SERVED_BY_ROLE`; and a feature that offers items is absent wherever ITEM_TRANSFER, which
    /// moves their bytes, is.
    func advertised(by role: PeerRole) -> ItemFeatureAvailability {
        var advertised = self
        let offering: Availability<Data>?
        switch (role, itemTransfer) {
        case (.systemPeer, _): offering = .absent(.notServedByRole, debugDetail: "")
        case (_, .absent(let reason, let detail)): offering = .absent(reason, debugDetail: detail)
        case (_, .available): offering = nil
        }
        if let offering {
            advertised.clipboard = offering
            advertised.drop = offering
            advertised.drag = offering
        }
        return advertised
    }
}

/// One endpoint's item machines: ITEM_TRANSFER, which moves offered items' bytes, and CLIPBOARD, DROP and
/// DRAG, which offer items over it.
struct ItemMachines: Sendable {
    private(set) var transfer: ItemTransfer
    private var clipboard: ClipboardOffers
    private var drop: DropOffers
    private var drag: DragOffers
    /// What this side serves, before its role and ITEM_TRANSFER decide what it advertises.
    private var served: ItemFeatureAvailability
    private let role: PeerRole
    /// A feature's advert changed since the last ``takeOutputs()``.
    private var advertChanged = false

    /// The machines of one connection for a side of `role` serving `availability`.
    init(_ availability: ItemFeatureAvailability, role: PeerRole, generation: ConnectionGeneration) {
        let advertised = availability.advertised(by: role)
        transfer = ItemTransfer(availability: advertised.itemTransfer, generation: generation)
        clipboard = ClipboardOffers(availability: advertised.clipboard)
        drop = DropOffers(availability: advertised.drop)
        drag = DragOffers(availability: advertised.drag, generation: generation)
        served = availability
        self.role = role
    }

    /// This side serves `feature`, one of `ItemFeatureAvailability.offering`, as `availability` says from now on.
    mutating func setAvailability(_ availability: Availability<Data>, of feature: FeatureID) {
        served[offering: feature] = availability
        let advertised = served.advertised(by: role)
        switch feature {
        case .clipboard: clipboard.availability = advertised.clipboard
        case .drop: drop.availability = advertised.drop
        case .drag: drag.availability = advertised.drag
        default: return assertionFailure("\(feature) offers no items")
        }
        advertChanged = true
    }

    /// Each machine's advert, by feature.
    var adverts: [(FeatureID, LocalAdvert)] {
        [
            (.itemTransfer, transfer.localAdvert), (.clipboard, clipboard.localAdvert), (.drop, drop.localAdvert),
            (.drag, drag.localAdvert),
        ]
    }

    /// Tells every machine of a connection-wide event.
    mutating func notify(_ event: FeatureEvent, connection: inout Connection) {
        transfer.handle(event, connection: &connection)
        clipboard.handle(event, connection: &connection)
        drop.handle(event, connection: &connection)
        drag.handle(event, connection: &connection)
    }

    /// Hands a stream event to the machine owning its kind.
    mutating func deliver(_ event: FeatureEvent, to owner: KindOwner, connection: inout Connection) {
        switch owner {
        case .itemTransfer:
            transfer.handle(event, connection: &connection)
        case .itemOffer:
            transfer.handleOffer(event, connection: &connection)
            drag.offersChanged(transfer, connection: &connection)
        case .dragTake:
            if case .opened(let stream, .dragTake(let token)) = event {
                drag.opened(stream, token: token, items: transfer, connection: &connection)
            } else {
                drag.handleTake(event, items: &transfer, connection: &connection)
            }
        case .clipboardRefusal:
            clipboard.heard(event, items: &transfer)
        case .power, .update, .logs:
            break
        #if DEBUG
        case .testBulk:
            break
        #endif
        }
    }

    /// Offers `offer` on `feature`'s offer kind for this side's role; nil when opened, or why not:
    /// `UNSUPPORTED_KIND` for a feature that offers no items, or one this role does not offer.
    mutating func offer(_ offer: ItemOffer, feature: FeatureID, connection: inout Connection) -> WireError? {
        switch feature {
        case .clipboard: clipboard.offer(offer, items: &transfer, connection: &connection)
        case .drop: drop.offer(offer, items: &transfer, connection: &connection)
        case .drag: drag.offer(offer, items: &transfer, connection: &connection)
        default: WireError(.unsupportedKind, debugDetail: "\(feature) offers no items")
        }
    }

    /// Host: asks the peer to offer its clipboard, by a request of `token`; nil when opened, or why not.
    mutating func requestClipboardOffer(_ token: Data, connection: inout Connection) -> WireError? {
        clipboard.requestOffer(token, items: &transfer, connection: &connection)
    }

    /// Peer: tells the host `refusal`; nil when its stream opened, or why not.
    mutating func tellClipboardRefusal(_ refusal: ClipboardRefusalValue, connection: inout Connection) -> WireError? {
        clipboard.tell(refusal, connection: &connection)
    }

    /// Withdraws this side's offer or request of `token`, RESET with `code`.
    mutating func withdraw(_ token: Data, code: ErrorCode, connection: inout Connection) {
        transfer.withdraw(token, code: code, connection: &connection)
    }

    /// Releases the far side's offer or request of `token`, END once it is whole.
    mutating func release(_ token: Data, connection: inout Connection) {
        transfer.release(token, connection: &connection)
    }

    /// Refuses the far side's offer or request of `token` with `error`.
    mutating func refuse(_ token: Data, _ error: WireError, connection: inout Connection) {
        transfer.refuse(token, error, connection: &connection)
    }

    /// Host: takes the peer's open drag offer of `token`.
    mutating func takeDrag(_ token: Data, connection: inout Connection) -> Result<DragTakeID, WireError> {
        drag.take(token, items: transfer, connection: &connection)
    }

    /// Host: tells the peer `control` on a take this side opened.
    mutating func control(_ id: DragTakeID, _ control: DragTakeControl, connection: inout Connection) {
        drag.control(id, control, connection: &connection)
    }

    /// Host: calls off a take this side opened.
    mutating func cancelTake(_ id: DragTakeID, connection: inout Connection) {
        drag.cancel(id, connection: &connection)
    }

    /// Peer: answers a take of its drag.
    mutating func answer(_ id: DragTakeID, _ answer: DragTakeAnswer, connection: inout Connection) {
        drag.answer(id, answer, items: &transfer, connection: &connection)
    }

    /// Pulls one representation of the far side's open offer, as `order` says, answering `request` when it
    /// opens or cannot.
    mutating func pull(_ request: ItemRequestID, _ order: ItemPullOrder, connection: inout Connection) {
        transfer.pull(request, order, connection: &connection)
    }

    /// Whether a pull's sink still owes its answer to a commit or an abort.
    var hasLandingsInFlight: Bool { transfer.hasLandingsInFlight }

    /// Cancels a pull this side opened.
    mutating func cancel(_ id: ItemPullID, connection: inout Connection) {
        transfer.cancel(id, connection: &connection)
    }

    /// Handles the item source's answer or the item sink's report.
    mutating func handle(_ input: ItemTransferInput, connection: inout Connection) {
        transfer.handle(input: input, connection: &connection)
    }

    /// Everything the machines emitted since the last call, each in its emission order, and whether a feature's
    /// advert changed.
    mutating func takeOutputs() -> (
        items: [ItemTransferOutput], drag: [DragTakeEvent], diagnostics: [Diagnostic], advertChanged: Bool
    ) {
        let items = transfer.takeOutputs()
        let drag = drag.takeOutputs()
        defer { advertChanged = false }
        return (items.outputs, drag.events, items.diagnostics + drag.diagnostics, advertChanged)
    }
}
