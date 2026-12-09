#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaWire

/// An item event of one peer's connection, as the hub hands it on under console authority: a peer's offer, and its
/// clipboard refusal, only from its feature's console peer, the serves of the owner's offers from any connection,
/// and every other event only about what the owner holds open there.
/// When the hub ends an item itself, its event closes `.resetLocally`: an offer `FEATURE_UNAVAILABLE`, with
/// why, while no peer is its feature's console peer, and every other end `CANCELLED`.
public enum HubItemEvent: Sendable, Equatable {
    /// An offer or pull on `PeerHandle`'s connection changed.
    case items(PeerHandle, ItemTransferEvent)
    /// A take of `PeerHandle`'s drag reported a step or ended.
    case dragTake(PeerHandle, DragTakeEvent)
    /// `FeatureID`'s console peer changed to this one, or to none. Once per change, after the ends of the
    /// offers the change took from the peer that lost it.
    case consolePeer(FeatureID, PeerHandle?)
}

extension ItemFeatureRouter where Peer == PeerHandle {
    /// Hands `event`, as the hub's `itemEvents` hears it, to its feature's owner.
    public func deliver(_ event: HubItemEvent) {
        switch event {
        case .items(let peer, let event): deliver(event, from: peer)
        case .dragTake(let peer, let event): deliver(event, from: peer)
        case .consolePeer(let feature, let peer): deliver(feature, usableOn: peer)
        }
    }
}

/// What the owner of the hub's item events holds open on one connection, each in the order it opened: the host's
/// offers and its clipboard offer requests, the peer's offers the hub forwarded, and the takes the owner opened.
/// The hub hands on an event about one of these only while it is held, so each ends toward the owner exactly once
/// and nothing about it follows its end, except the serves of a host offer: their events reach the owner whether or
/// not the offer is still held.
struct HubOpenItems: Sendable {
    struct Offer: Sendable, Equatable {
        var token: Data
        var feature: FeatureID
    }

    var hostOffers: [Offer] = []
    /// The tokens of the host's requests that the peer offer its clipboard.
    var hostRequests: [Data] = []
    var forwardedOffers: [Offer] = []
    var takes: [DragTakeID] = []
}

/// Console authority over items. A feature's offers, the host's and the peer's, live only on that feature's
/// console peer, as `consolePeer(for:)` reads it now: a peer's offer from any other connection is released
/// unforwarded, and once a feature's console peer changes, the host's offers of it on the peer that lost it
/// are withdrawn and the offers the hub forwarded from that peer released. A connection that leaves the peer
/// set hands on nothing more but the ends of the pulls the owner opened there and the events of the serves of the
/// owner's offers, so everything else the owner held on it ends there. Each such end reaches the owner as the event
/// it stands for, closed as ``HubItemEvent`` says.
///
/// A pull ends toward the owner only as its connection's core ends it, once the pull's sink holds nothing of it
/// but what it published, so no landing outlives the end its owner hears; that end can follow the connection's
/// `.closed`. A serve's events are the owner's whatever the connection's standing, so every serve whose content the
/// owner was asked for reaches it ended, once, before the connection's `.closed`. The hub closes the connection it
/// displaces from the peer set, which ends every pull and serve there.
extension AgentHubState {
    /// What console authority does with item event `event` of `handle`'s connection: whether the owner hears
    /// it, and the command the connection is sent instead.
    mutating func admit(
        _ event: ItemTransferEvent, from handle: PeerHandle
    ) -> (forward: Bool, command: ItemCommand?) {
        guard var entry = connections[handle] else {
            // A pull's end can follow its connection's `.closed`.
            guard case .pullEnded(_, let id, _) = event else { return (false, nil) }
            return (endPull(id, on: handle), nil)
        }
        defer { connections[handle] = entry }
        switch event {
        case .offerReceived(let header):
            guard consolePeer(for: header.feature) == handle else {
                return (false, .release(token: header.token))
            }
            entry.items.forwardedOffers.append(HubOpenItems.Offer(token: header.token, feature: header.feature))
            return (true, nil)
        case .offerEnded(_, .local, let token, _):
            return (entry.items.hostOffers.removeFirst(where: { $0.token == token }), nil)
        case .offerEnded(_, .remote, let token, _):
            return (entry.items.forwardedOffers.removeFirst(where: { $0.token == token }), nil)
        case .requestEnded(.local, let token, _):
            return (entry.items.hostRequests.removeFirst(where: { $0 == token }), nil)
        case .offerRequested, .requestEnded(.remote, _, _):
            // A peer's request: the connection refuses a peer opening one before it reaches here.
            return (false, nil)
        case .clipboardRefused:
            return (consolePeer(for: .clipboard) == handle, nil)
        case .pullAdvanced(_, let id, _):
            return (entry.peer != nil && pulls[handle]?.contains { $0.id == id } == true, nil)
        case .pullEnded(_, let id, _):
            return (endPull(id, on: handle), nil)
        case .serveAdvanced, .serveEnded:
            // A serve is of an offer the owner made, and its content was asked of the owner itself.
            return (true, nil)
        }
    }

    /// Whether the owner hears the end of pull `id` of `handle`'s connection: one it holds, which it then no
    /// longer does.
    private mutating func endPull(_ id: ItemPullID, on handle: PeerHandle) -> Bool {
        guard var held = pulls[handle], held.removeFirst(where: { $0.id == id }) else { return false }
        pulls[handle] = held.isEmpty ? nil : held
        return true
    }

    /// Whether the owner hears `event` of `handle`'s connection's drag takes.
    mutating func admit(_ event: DragTakeEvent, from handle: PeerHandle) -> Bool {
        switch event {
        case .requested, .control, .cancelled:
            // A peer's event: its host never emits one.
            return false
        case .report(let id, _):
            return connections[handle]?.items.takes.contains(id) ?? false
        case .ended(let id, _):
            return connections[handle]?.items.takes.removeFirst(where: { $0 == id }) ?? false
        }
    }

    /// Whether `handle`'s connection is a peer.
    func isPeer(_ handle: PeerHandle) -> Bool {
        connections[handle]?.peer != nil
    }

    /// The feature of the offer of `token` the hub forwarded from `handle`'s connection and still holds.
    func forwardedFeature(_ token: Data, on handle: PeerHandle) -> FeatureID? {
        connections[handle]?.items.forwardedOffers.first { $0.token == token }?.feature
    }

    /// Records what `reply`, the answer of `handle`'s connection to `pending`, opened there.
    mutating func opened(_ pending: ItemRequests<PeerHandle>.Pending, _ reply: ItemReply, on handle: PeerHandle) {
        switch (pending.command, reply) {
        case (.offer(_, let offer, let feature), .opened(nil)):
            connections[handle]?.items.hostOffers.append(HubOpenItems.Offer(token: offer.token, feature: feature))
        case (.requestClipboardOffer(_, let token), .opened(nil)):
            connections[handle]?.items.hostRequests.append(token)
        case (.pull, .pulled(.success(let id))):
            guard let feature = pending.feature else { break }
            pulls[handle, default: []].append((id, feature))
        case (_, .took(.success(let id))):
            connections[handle]?.items.takes.append(id)
        default:
            break
        }
    }

    /// Ends everything the owner holds where console authority no longer allows it: each offer on a connection
    /// that is not its feature's console peer, and, on a connection that is no peer, its takes too.
    /// Returns, in order, each command to send and each event to hand on. An offer of the host's is withdrawn as
    /// the feature becoming unusable on that connection — `DISABLED_BY_POLICY` when the policy turned it off,
    /// `CAPABILITY_WITHDRAWN` otherwise, as ``Connection`` resets a stream of an unusable feature — never as the
    /// host withdrawing it: the far side reads `CANCELLED` as the host's clipboard moving on.
    mutating func settleItems() -> [(handle: PeerHandle, command: ItemCommand?, event: HubItemEvent)] {
        let console = Dictionary(
            uniqueKeysWithValues: ItemFeatureAvailability.offering.map { ($0, consolePeer(for: $0)) })
        var ended: [(handle: PeerHandle, command: ItemCommand?, event: HubItemEvent)] = []
        for handle in connections.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard var items = connections[handle]?.items else { continue }
            let isPeer = connections[handle]?.peer != nil
            func held(_ feature: FeatureID) -> Bool { console[feature] == handle }
            func closure(_ feature: FeatureID) -> StreamClosure {
                guard (console[feature] ?? nil) == nil else { return Self.endedByHub }
                return .resetLocally(WireError(.featureUnavailable, absence: consoleAbsence(of: feature)))
            }
            func code(_ feature: FeatureID) -> ErrorCode {
                guard (console[feature] ?? nil) == nil else { return .capabilityWithdrawn }
                let absence = consoleAbsence(of: feature)
                return absence == .disabledByPolicy ? .disabledByPolicy : .capabilityWithdrawn
            }
            for offer in items.hostOffers where !held(offer.feature) {
                let end = ItemTransferEvent.offerEnded(
                    offer.feature, .local, token: offer.token, closure(offer.feature))
                ended.append((handle, .withdraw(token: offer.token, code: code(offer.feature)), .items(handle, end)))
            }
            for token in items.hostRequests where !held(.clipboard) {
                let end = ItemTransferEvent.requestEnded(.local, token: token, closure(.clipboard))
                ended.append((handle, .withdraw(token: token, code: code(.clipboard)), .items(handle, end)))
            }
            for offer in items.forwardedOffers where !held(offer.feature) {
                let end = ItemTransferEvent.offerEnded(
                    offer.feature, .remote, token: offer.token, closure(offer.feature))
                ended.append((handle, .release(token: offer.token), .items(handle, end)))
            }
            items.hostOffers.removeAll { !held($0.feature) }
            if !held(.clipboard) { items.hostRequests = [] }
            items.forwardedOffers.removeAll { !held($0.feature) }
            if !isPeer {
                for id in items.takes {
                    ended.append((handle, nil, .dragTake(handle, .ended(id, .closed(Self.endedByHub)))))
                }
                items.takes = []
            }
            connections[handle]?.items = items
        }
        return ended
    }

    /// A `.consolePeer` event for each feature that offers items whose console peer is no longer the one the
    /// last said, which it records.
    mutating func consoleChanges() -> [HubItemEvent] {
        var changes: [HubItemEvent] = []
        for feature in ItemFeatureAvailability.offering.sorted(by: { $0.rawValue < $1.rawValue }) {
            let peer = consolePeer(for: feature)
            guard peer != itemConsole[feature] else { continue }
            itemConsole[feature] = peer
            changes.append(.consolePeer(feature, peer))
        }
        return changes
    }

    /// How an item the hub ended for console authority closed, but for an offer of a feature no peer is the
    /// console peer of.
    static let endedByHub = StreamClosure.resetLocally(
        WireError(.cancelled, debugDetail: "not on the feature's console peer"))
}

extension Array {
    /// Removes the first element `predicate` accepts; whether there was one.
    fileprivate mutating func removeFirst(where predicate: (Element) -> Bool) -> Bool {
        guard let index = firstIndex(where: predicate) else { return false }
        remove(at: index)
        return true
    }
}
