#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// An endpoint owner's number for one item command it awaits an answer to; the owner draws it.
public struct ItemRequestID: Hashable, Sendable {
    /// The owner's number.
    public var rawValue: UInt64

    /// Creates an id.
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// What an endpoint's owner asks of its item machines, the one way in. Each command that carries an
/// `ItemRequestID` is answered by exactly one `ItemReply` event of that id, emitted before any event the
/// command caused. A command the driver receives after the connection finished, and a pull still waiting for a
/// stream slot when the connection ends, is never answered; one answered while the connection is closing
/// follows `.closed`.
public enum ItemCommand: Sendable, Equatable {
    /// Offer on `feature`'s offer kind: CLIPBOARD, once it opens releasing every clipboard offer of the far side's
    /// and withdrawing this side's previous one, DROP from the host, or DRAG from a peer; answered `.opened`, refused
    /// `UNSUPPORTED_KIND` for a kind this side does not open.
    case offer(ItemRequestID, ItemOffer, feature: FeatureID)
    /// Host: ask the peer to offer its clipboard, by a request of `token`, 16 bytes no open offer or request of
    /// this side holds, which withdraws no clipboard offer; answered `.opened`, refused `UNSUPPORTED_KIND`
    /// from a peer. The peer answers with a clipboard offer naming `token` in ``ItemOffer/request``; the
    /// request's one `.requestEnded(.local, token:)` closes `.completed` once the peer released it and that offer,
    /// if one opened, arrived whole — after its `.offerReceived` — or as that offer's stream closed when it ended
    /// before it was whole, or `.resetByPeer` with why the peer offers nothing. Withdrawing it before the peer
    /// released it calls it off.
    case requestClipboardOffer(ItemRequestID, token: Data)
    /// Peer: tell the host what this side's clipboard did not do, on a `CLIPBOARD_REFUSAL` opened and ENDed at
    /// once, which the host hears as `.clipboardRefused`; answered `.opened`, refused `UNSUPPORTED_KIND` from the
    /// host.
    case tellClipboardRefusal(ItemRequestID, ClipboardRefusalValue)
    /// Withdraw this side's offer or request of `token`, RESET with `code`; its `.offerEnded` or
    /// `.requestEnded` follows.
    case withdraw(token: Data, code: ErrorCode)
    /// Release the far side's offer of `token`: this side pulls nothing more of it — or a peer's answered
    /// request. Once the offer is whole the release is END. Releasing a taken drag offer completes the drag.
    case release(token: Data)
    /// Refuse the far side's offer or request of `token`: RESET with `error`, so its opener hears why this side
    /// pulls nothing of it, or offers nothing for it.
    case refuse(token: Data, WireError)
    /// Pull one representation of the far side's open offer, landing it as the order says; answered `.pulled`
    /// when the pull opens — while every stream slot is held, once one frees for it — or cannot.
    case pull(ItemRequestID, ItemPullOrder)
    /// Cancel a pull this side opened; its `.pullEnded` follows.
    case cancel(ItemPullID)
    /// Host: take the peer's open drag offer of `token`; answered `.took`, refused `ITEM_OFFER_STALE` when no
    /// drag offer of `token` is open.
    case takeDrag(ItemRequestID, token: Data)
    /// Host: tell the peer `DragTakeControl` on a take this side opened; dropped once the take has ended.
    case controlTake(DragTakeID, DragTakeControl)
    /// Host: call off a take this side opened, before any release onto its catcher; its `.dragTake(.ended)`
    /// follows.
    case cancelTake(DragTakeID)
    /// Decode item `item` of the far side's open offer of `token`; answered `.read`.
    case read(ItemRequestID, token: Data, item: UInt32)
}

/// An endpoint's answer to an `ItemCommand`.
public enum ItemReply: Sendable, Equatable {
    /// The stream an offer, a clipboard offer request or a clipboard refusal opens opened (nil), or why not.
    case opened(WireError?)
    /// The pull's id, whose one `.pullEnded` follows, or why it was not opened.
    case pulled(Result<ItemPullID, WireError>)
    /// The take's id, whose reports and one `.dragTake(.ended)` follow, or why it was not opened.
    case took(Result<DragTakeID, WireError>)
    /// The item, decoded now; nil when no such item is held. Each FILE and FOLDER representation's name passes
    /// `PathComponent.isValid`, and each INLINE one's is empty.
    case read(OfferedItem?)
}

extension ItemMachines {
    /// Carries out `command`: the answer it owes and the id it answers, or nil for a command answered by none.
    mutating func perform(_ command: ItemCommand, connection: inout Connection) -> (ItemRequestID, ItemReply)? {
        switch command {
        case .offer(let id, let offer, let feature):
            return (id, .opened(self.offer(offer, feature: feature, connection: &connection)))
        case .requestClipboardOffer(let id, let token):
            return (id, .opened(requestClipboardOffer(token, connection: &connection)))
        case .tellClipboardRefusal(let id, let refusal):
            return (id, .opened(tellClipboardRefusal(refusal, connection: &connection)))
        case .withdraw(let token, let code):
            withdraw(token, code: code, connection: &connection)
        case .release(let token):
            release(token, connection: &connection)
        case .refuse(let token, let error):
            refuse(token, error, connection: &connection)
        case .pull(let id, let order):
            // Answered through the machine's outputs: a pull waiting for a stream slot is answered when it opens.
            pull(id, order, connection: &connection)
        case .cancel(let pull):
            cancel(pull, connection: &connection)
        case .takeDrag(let id, let token):
            return (id, .took(takeDrag(token, connection: &connection)))
        case .controlTake(let take, let control):
            self.control(take, control, connection: &connection)
        case .cancelTake(let take):
            cancelTake(take, connection: &connection)
        case .read(let id, let token, let item):
            return (id, .read(transfer.offers.remoteItem(token, Int(item))))
        }
        return nil
    }
}
