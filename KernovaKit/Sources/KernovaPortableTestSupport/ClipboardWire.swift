#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaSynchronization
import KernovaWire

/// The work a set of ``ClipboardWire``s has handed the ends and not yet seen run: a mark queued on the main queue
/// behind each completion it calls and each batch of events it delivers. What those queued in an end's inbox runs
/// as main-actor jobs, which the main queue runs in order, so it runs before the mark does.
public final class ClipboardWireWork: Sendable {
    private let pending = Locked(0)
    /// Fires each time a piece of that work ran; await it instead of polling.
    public let changed = AsyncGate()

    /// No work handed over.
    public init() {}

    /// Whether nothing handed over is still queued.
    public var isIdle: Bool { pending.withLock { $0 == 0 } }

    /// Queues a mark behind whatever the caller just queued on the main queue, counted until it has run.
    public func mark() {
        pending.withLock { $0 += 1 }
        DispatchQueue.main.async {
            self.pending.withLock { $0 -= 1 }
            self.changed.notify()
        }
    }
}

/// One CLIPBOARD connection between a host's end and a guest's, in memory, with the item registry's rules a
/// clipboard end relies on: a side's call takes effect on its own side at once — its events reach its end after the
/// call's answer — and reaches the far side only when the test delivers it, one message at a time, in order. A
/// side's clipboard offer, once it opens, releases every offer of the far side's it holds and withdraws its own
/// previous one `ITEM_OFFER_REPLACED`; only the host opens a request, which is no offer, and which ends as
/// ``ItemCommand/requestClipboardOffer(_:token:)`` says; only the guest tells a refusal; a call naming a token its
/// side does not hold changes nothing. Once ``cut()``, it carries nothing more.
///
/// An offer's open is answered at once, or — on a wire that holds opens — only when the test answers it
/// (``answerOldestOpen(of:)``): the far side may hear the offer first, as on a real connection, where the answer
/// hops through the opener's queues.
public final class ClipboardWire: Sendable {
    public enum Side: Sendable, Hashable, CaseIterable {
        case host, guest

        public var far: Side { self == .host ? .guest : .host }
    }

    /// What crosses toward one side.
    public enum Message: Sendable, Equatable {
        /// The far side opened this offer.
        case opened(ItemSetHeaderValue, [OfferedItem])
        /// The host asks this side to offer its clipboard.
        case requested(token: Data)
        /// The far side withdrew its offer or request.
        case withdrawn(token: Data, code: ErrorCode)
        /// The far side let this side's offer or request go.
        case released(token: Data)
        /// The far side refused this side's offer or request.
        case refused(token: Data, error: WireError)
        /// The guest told the host what its clipboard did not do.
        case toldRefusal(ClipboardRefusalValue)
    }

    /// One side's open offer.
    public struct Open: Sendable {
        public let header: ItemSetHeaderValue
        public let items: [OfferedItem]
    }

    /// A request of the host's as its item registry holds it, until the guest released it and the offer answering
    /// it, if one opened, arrived whole or ended.
    private struct HostRequest: Sendable {
        var released = false
        var answer: Answer?
    }

    private enum Answer: Sendable {
        /// The guest opened it, and the host does not hold it whole.
        case arriving(Data)
        case whole
        case ended(StreamClosure)
    }

    private struct State: Sendable {
        var local: [Side: [Data: Open]] = [.host: [:], .guest: [:]]
        var remote: [Side: [Data: [OfferedItem]]] = [.host: [:], .guest: [:]]
        /// The host's requests, on its side and as the guest holds them.
        var localRequests: [Data: HostRequest] = [:]
        var remoteRequests: Set<Data> = []
        /// The messages toward each side, oldest first.
        var queues: [Side: [Message]] = [.host: [], .guest: []]
        /// Every offer each side opened, in order.
        var opened: [Side: [ItemOffer]] = [.host: [], .guest: []]
        /// Every request the host opened, in order.
        var requests: [Data] = []
        /// Each side's opens still to be answered, oldest first: the offer's token, the answer, and the events
        /// the open caused.
        var unanswered: [Side: [(token: Data, answer: @Sendable () -> Void, events: [ItemTransferEvent])]] = [
            .host: [], .guest: [],
        ]
        var nextStream: UInt32 = 1
        var cut = false
    }

    private let state = Locked(State())
    private let holdsOpens: Bool
    private let work: ClipboardWireWork
    /// Hands an event to a side's end, on any queue.
    private let deliver: @Sendable (Side, ItemTransferEvent, ClipboardWire) -> Void
    /// Pull `id`'s content from a side's end, asked off the main thread.
    private let content: @Sendable (Side, ItemPullID, PullRequest) -> Result<ItemContent, WireError>

    public init(
        work: ClipboardWireWork, holdsOpens: Bool = false,
        deliver: @escaping @Sendable (Side, ItemTransferEvent, ClipboardWire) -> Void,
        content: @escaping @Sendable (Side, ItemPullID, PullRequest) -> Result<ItemContent, WireError> = { _, _, _ in
            .failure(WireError(.itemRepresentationUnavailable))
        }
    ) {
        self.work = work
        self.holdsOpens = holdsOpens
        self.deliver = deliver
        self.content = content
    }

    /// `side`'s item calls.
    public func link(_ side: Side) -> Link { Link(wire: self, side: side) }

    /// The host's link, which can also ask the guest for its clipboard.
    public var hostLink: HostLink { HostLink(items: link(.host)) }

    /// The guest's link, which can also tell the host a refusal.
    public var guestLink: GuestLink { GuestLink(items: link(.guest)) }

    // MARK: What the test sees

    /// The messages toward `side` not yet delivered, oldest first.
    public func queue(toward side: Side) -> [Message] { state.withLock { $0.queues[side] ?? [] } }

    /// `side`'s open offers, by token.
    public func open(_ side: Side) -> [Data: Open] { state.withLock { $0.local[side] ?? [:] } }

    /// The host's requests its side holds, not yet ended.
    public var openRequests: Set<Data> { state.withLock { Set($0.localRequests.keys) } }

    /// Every offer `side` opened, in order.
    public func opened(_ side: Side) -> [ItemOffer] { state.withLock { $0.opened[side] ?? [] } }

    /// Every request the host opened, in order.
    public var requests: [Data] { state.withLock(\.requests) }

    /// The tokens of `side`'s offers whose opens are still to be answered, oldest first.
    public func unansweredOpens(_ side: Side) -> [Data] { state.withLock { $0.unanswered[side]?.map(\.token) ?? [] } }

    /// Answers `side`'s oldest open still to be answered, then hands it the events the open caused.
    public func answerOldestOpen(of side: Side) {
        let open = state.withLock { state in
            state.unanswered[side]?.isEmpty == false ? state.unanswered[side]?.removeFirst() : nil
        }
        guard let open else { return }
        open.answer()
        work.mark()
        hand(open.events, to: side)
    }

    /// The oldest message toward `side`, an offer, never reaches its end: `side`'s item registry resets it
    /// `TOO_LARGE`, as it does an offer over the budget its far side's open offers share.
    public func refuseOverBudget(toward side: Side) {
        let events = state.withLock { state -> [ItemTransferEvent] in
            guard case .opened(let header, _)? = state.queues[side]?.first else { return [] }
            state.queues[side]?.removeFirst()
            let error = WireError(.tooLarge)
            state.queues[side.far]?.append(.refused(token: header.token, error: error))
            return side == .host ? Self.answer(header.token, .ended(.resetLocally(error)), &state) : []
        }
        hand(events, to: side)
    }

    /// Ends the connection: nothing queued arrives, and nothing more is carried.
    public func cut() {
        state.withLock { state in
            state.cut = true
            state.queues = [.host: [], .guest: []]
            state.local = [.host: [:], .guest: [:]]
            state.remote = [.host: [:], .guest: [:]]
            state.localRequests = [:]
            state.remoteRequests = []
        }
    }

    /// Delivers the oldest message toward `side`, returning it; nil when none is queued. One ending an offer of
    /// `side`'s whose open is still to be answered answers it first, and arrives after the answer: the far side's
    /// end of an offer reaches its opener after the open's answer, which the connection gave before the far side
    /// could hear of the offer.
    @discardableResult
    public func deliverNext(toward side: Side) -> Message? {
        let answering: Data? = state.withLock { state in
            switch state.queues[side]?.first {
            case .released(let token)?, .refused(let token, _)?:
                state.unanswered[side]?.contains { $0.token == token } == true ? token : nil
            default:
                nil
            }
        }
        if let answering {
            while let oldest = unansweredOpens(side).first {
                answerOldestOpen(of: side)
                if oldest == answering { break }
            }
        }
        let (message, events) = state.withLock { state -> (Message?, [ItemTransferEvent]) in
            guard let message = state.queues[side]?.first else { return (nil, []) }
            state.queues[side]?.removeFirst()
            switch message {
            case .opened(let header, let items):
                state.remote[side]?[header.token] = items
                let answered = side == .host ? Self.answer(header.token, .whole, &state) : []
                return (message, [.offerReceived(header)] + answered)
            case .requested(let token):
                state.remoteRequests.insert(token)
                return (message, [.offerRequested(token: token)])
            case .withdrawn(let token, let code):
                let closure = StreamClosure.resetByPeer(WireError(code))
                if state.remote[side]?.removeValue(forKey: token) != nil {
                    return (message, [.offerEnded(.clipboard, .remote, token: token, closure)])
                }
                guard side == .guest, state.remoteRequests.remove(token) != nil else { return (message, []) }
                return (message, [.requestEnded(.remote, token: token, closure)])
            case .released(let token):
                if state.local[side]?.removeValue(forKey: token) != nil {
                    return (message, [.offerEnded(.clipboard, .local, token: token, .completed(remoteEndBody: Data()))])
                }
                guard side == .host, state.localRequests[token] != nil else { return (message, []) }
                state.localRequests[token]?.released = true
                return (message, Self.endRequest(token, &state))
            case .refused(let token, let error):
                if state.local[side]?.removeValue(forKey: token) != nil {
                    return (message, [.offerEnded(.clipboard, .local, token: token, .resetByPeer(error))])
                }
                guard side == .host, state.localRequests.removeValue(forKey: token) != nil else { return (message, []) }
                return (message, [.requestEnded(.local, token: token, .resetByPeer(error))])
            case .toldRefusal(let refusal):
                return (message, [.clipboardRefused(refusal)])
            }
        }
        hand(events, to: side)
        return message
    }

    /// The guest's offer of `token`, if it answers a request of the host's still arriving, arrived whole or ended
    /// as `answer` says: the request's end, once it has one.
    private static func answer(_ token: Data, _ answer: Answer, _ state: inout State) -> [ItemTransferEvent] {
        guard
            let request = state.localRequests.first(where: {
                if case .arriving(token)? = $0.value.answer { true } else { false }
            })?.key
        else { return [] }
        state.localRequests[request]?.answer = answer
        return endRequest(request, &state)
    }

    /// The host's request `token` ends once the guest released it and its answer, if one opened, arrived whole
    /// or ended: `.completed` unless that answer ended first.
    private static func endRequest(_ token: Data, _ state: inout State) -> [ItemTransferEvent] {
        guard let request = state.localRequests[token], request.released else { return [] }
        let closure: StreamClosure
        switch request.answer {
        case .arriving?: return []
        case .ended(let ended)?: closure = ended
        case .whole?, nil: closure = .completed(remoteEndBody: Data())
        }
        state.localRequests[token] = nil
        return [.requestEnded(.local, token: token, closure)]
    }

    // MARK: The calls

    fileprivate func offer(_ offer: ItemOffer, from side: Side, _ completion: @escaping @Sendable (WireError?) -> Void)
    {
        let answered = state.withLock { state -> Bool in
            guard !state.cut else { return false }
            var events: [ItemTransferEvent] = []
            for token in (state.remote[side] ?? [:]).keys {
                events += Self.endRemote(
                    token, .released(token: token), .completed(remoteEndBody: Data()), from: side, &state)
            }
            for token in (state.local[side] ?? [:]).keys {
                events += Self.withdraw(token, .itemOfferReplaced, from: side, &state)
            }
            let header = ItemSetHeaderValue(
                feature: .clipboard, token: offer.token, concealed: offer.concealed, count: offer.items.count,
                request: offer.request)
            state.local[side]?[offer.token] = Open(header: header, items: offer.items)
            if side == .guest, state.localRequests[offer.request]?.answer == nil {
                state.localRequests[offer.request]?.answer = .arriving(offer.token)
            }
            state.queues[side.far]?.append(.opened(header, offer.items))
            state.opened[side]?.append(offer)
            state.unanswered[side]?.append((token: offer.token, answer: { completion(nil) }, events: events))
            return true
        }
        guard answered else {
            completion(WireError(.cancelled, debugDetail: "the connection ended"))
            return work.mark()
        }
        if !holdsOpens { answerOldestOpen(of: side) }
    }

    fileprivate func requestOffer(_ token: Data, _ completion: @escaping @Sendable (WireError?) -> Void) {
        let refusal = state.withLock { state -> WireError? in
            guard !state.cut else { return WireError(.cancelled, debugDetail: "the connection ended") }
            state.localRequests[token] = HostRequest()
            state.queues[.guest]?.append(.requested(token: token))
            state.requests.append(token)
            return nil
        }
        completion(refusal)
        work.mark()
    }

    fileprivate func tellRefusal(
        _ refusal: ClipboardRefusalValue, _ completion: @escaping @Sendable (WireError?) -> Void
    ) {
        let refused = state.withLock { state -> WireError? in
            guard !state.cut else { return WireError(.cancelled, debugDetail: "the connection ended") }
            state.queues[.host]?.append(.toldRefusal(refusal))
            return nil
        }
        completion(refused)
        work.mark()
    }

    fileprivate func withdraw(_ token: Data, code: ErrorCode, from side: Side) {
        let events = state.withLock { state in Self.withdraw(token, code, from: side, &state) }
        hand(events, to: side)
    }

    private static func withdraw(_ token: Data, _ code: ErrorCode, from side: Side, _ state: inout State)
        -> [ItemTransferEvent]
    {
        let closure = StreamClosure.resetLocally(WireError(code))
        if state.local[side]?.removeValue(forKey: token) != nil {
            state.queues[side.far]?.append(.withdrawn(token: token, code: code))
            return [.offerEnded(.clipboard, .local, token: token, closure)]
        }
        // A request the guest released is closed: withdrawing it changes nothing.
        guard side == .host, state.localRequests[token]?.released == false else { return [] }
        state.localRequests[token] = nil
        state.queues[.guest]?.append(.withdrawn(token: token, code: code))
        return [.requestEnded(.local, token: token, closure)]
    }

    fileprivate func release(_ token: Data, from side: Side) {
        let events = state.withLock { state in
            Self.endRemote(token, .released(token: token), .completed(remoteEndBody: Data()), from: side, &state)
        }
        hand(events, to: side)
    }

    fileprivate func refuse(_ token: Data, _ error: WireError, from side: Side) {
        let events = state.withLock { state in
            Self.endRemote(token, .refused(token: token, error: error), .resetLocally(error), from: side, &state)
        }
        hand(events, to: side)
    }

    /// Ends the far side's offer or request of `token` from `side`, telling the far side `message`.
    private static func endRemote(
        _ token: Data, _ message: Message, _ closure: StreamClosure, from side: Side, _ state: inout State
    ) -> [ItemTransferEvent] {
        if state.remote[side]?.removeValue(forKey: token) != nil {
            state.queues[side.far]?.append(message)
            return [.offerEnded(.clipboard, .remote, token: token, closure)]
        }
        guard side == .guest, state.remoteRequests.remove(token) != nil else { return [] }
        state.queues[.host]?.append(message)
        return [.requestEnded(.remote, token: token, closure)]
    }

    fileprivate func readItem(_ token: Data, item: UInt32, from side: Side) -> OfferedItem? {
        state.withLock { state in
            guard let items = state.remote[side]?[token], items.indices.contains(Int(item)) else { return nil }
            return items[Int(item)]
        }
    }

    /// Opens a pull and serves it at once from the far side's end, landing it as its order says, then tells the
    /// puller and the server how it ended.
    fileprivate func pull(
        _ order: ItemPullOrder, from side: Side,
        _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
    ) {
        let id = state.withLock { state -> ItemPullID? in
            guard !state.cut, state.remote[side]?[order.request.token] != nil else { return nil }
            defer { state.nextStream += 2 }
            return ItemPullID(
                generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: state.nextStream))
        }
        guard let id else {
            completion(.failure(WireError(.itemOfferStale)))
            return work.mark()
        }
        completion(.success(id))
        work.mark()
        DispatchQueue.global().async { [self] in
            let content = content(side.far, id, order.request)
            let result = Self.land(content, as: order.landing)
            deliver(side, .pullEnded(.clipboard, id, result), self)
            deliver(side.far, .serveEnded(.clipboard, id, order.request, Self.served(content, result)), self)
        }
    }

    /// How the server hears a pull it answered with `content` and that landed as `result`: its own failure as its
    /// reset, the puller's as the puller's verdict.
    private static func served(_ content: Result<ItemContent, WireError>, _ result: ItemPullResult) -> ItemServeResult {
        if case .failure(let error) = content { return .closed(.resetLocally(error)) }
        if case .failed(let error) = result { return .failed(error) }
        return .landed
    }

    private static func land(_ content: Result<ItemContent, WireError>, as landing: ItemLanding) -> ItemPullResult {
        switch (content, landing) {
        case (.failure(let error), _):
            return .failed(error)
        case (.success(.inline(let data)), .memory):
            return .landed(.inline(data))
        case (.success(.inline(let data)), .staged(let directory, let name)):
            let named: Data
            switch name {
            case .exactly(let exact), .keepingBoth(let exact): named = exact
            case .carriedByRoot:
                return .failed(WireError(.writeFailed, debugDetail: "this wire lands only INLINE representations"))
            }
            let url = URL(fileURLWithPath: directory).appendingPathComponent(String(decoding: named, as: UTF8.self))
            guard (try? data.write(to: url)) != nil else { return .failed(WireError(.writeFailed)) }
            return .landed(.named(named))
        case (.success, _):
            return .failed(WireError(.writeFailed, debugDetail: "this wire lands only INLINE representations"))
        }
    }

    /// Hands `events` to `side`'s end, unless the connection was cut: a cut connection's events reach no end, each
    /// having left it as the connection did.
    private func hand(_ events: [ItemTransferEvent], to side: Side) {
        guard !events.isEmpty, !state.withLock(\.cut) else { return }
        for event in events { deliver(side, event, self) }
        work.mark()
    }

    /// One side's item calls into the wire.
    public struct Link: ClipboardItemLink {
        let wire: ClipboardWire
        let side: Side

        public func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
            wire.offer(offer, from: side, completion)
        }

        public func withdrawOffer(_ token: Data, code: ErrorCode) { wire.withdraw(token, code: code, from: side) }
        public func releaseOffer(_ token: Data) { wire.release(token, from: side) }
        public func refuseOffer(_ token: Data, _ error: WireError) { wire.refuse(token, error, from: side) }

        public func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
            completion(wire.readItem(token, item: item, from: side))
            wire.work.mark()
        }

        public func pullItem(
            _ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
        ) {
            wire.pull(order, from: side, completion)
        }

        public func cancelPull(_ id: ItemPullID) {}

        public func order(
            token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
            budget: ByteBudget?
        ) throws(WireError) -> ItemPullOrder {
            var request = PullRequest()
            request.token = token
            request.item = item
            request.representation = representation
            request.byteCeiling = byteCeiling
            return ItemPullOrder(request, landing: landing, budget: budget)
        }
    }

    /// The host's calls into the wire: its item calls, and its requests that the guest offer its clipboard.
    public struct HostLink: ClipboardHostItemLink {
        let items: Link

        public func requestOffer(_ token: Data, _ completion: @escaping @Sendable (WireError?) -> Void) {
            items.wire.requestOffer(token, completion)
        }

        public func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
            items.offerItems(offer, completion)
        }

        public func withdrawOffer(_ token: Data, code: ErrorCode) { items.withdrawOffer(token, code: code) }
        public func releaseOffer(_ token: Data) { items.releaseOffer(token) }
        public func refuseOffer(_ token: Data, _ error: WireError) { items.refuseOffer(token, error) }

        public func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
            items.readItem(token, item: item, completion)
        }

        public func pullItem(
            _ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
        ) {
            items.pullItem(order, completion)
        }

        public func cancelPull(_ id: ItemPullID) { items.cancelPull(id) }

        public func order(
            token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
            budget: ByteBudget?
        ) throws(WireError) -> ItemPullOrder {
            try items.order(
                token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
                budget: budget)
        }
    }

    /// The guest's calls into the wire: its item calls, and its refusals told to the host.
    public struct GuestLink: ClipboardGuestItemLink {
        let items: Link

        public func tellRefusal(
            _ refusal: ClipboardRefusalValue, _ completion: @escaping @Sendable (WireError?) -> Void
        ) {
            items.wire.tellRefusal(refusal, completion)
        }

        public func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
            items.offerItems(offer, completion)
        }

        public func withdrawOffer(_ token: Data, code: ErrorCode) { items.withdrawOffer(token, code: code) }
        public func releaseOffer(_ token: Data) { items.releaseOffer(token) }
        public func refuseOffer(_ token: Data, _ error: WireError) { items.refuseOffer(token, error) }

        public func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
            items.readItem(token, item: item, completion)
        }

        public func pullItem(
            _ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
        ) {
            items.pullItem(order, completion)
        }

        public func cancelPull(_ id: ItemPullID) { items.cancelPull(id) }

        public func order(
            token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
            budget: ByteBudget?
        ) throws(WireError) -> ItemPullOrder {
            try items.order(
                token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
                budget: budget)
        }
    }
}
#endif
