#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import DequeModule
import KernovaWire

/// The serving side of ITEM_PULL: checks the pull against this side's open offers, then sends exactly the
/// container its source produces, a read at a time, and ENDs once the source reports it finished. Each read
/// is a reservation of the connection's raw budget, so however many pulls are served at once, an answer
/// within its read always fits; the connection refuses a puller's END that precedes this side's
/// (`acceptorEndsFirst`). Once this side ENDs, the puller holds the whole container and only its outcome is
/// left, so the end of the offer no longer resets the pull. A pull exists from its `.serve` to its stream's
/// close, which alone emits its `.release` and its one `.serveEnded`. It emits a `.serveAdvanced` for each change
/// in how far the source reports reading it, before that.
struct ItemPullServer: Sendable {
    private struct Pull: Sendable {
        var id: ItemPullID
        var feature: FeatureID
        var request: PullRequest
        /// The bytes the outstanding read reserved, the most it may return; nil when none is outstanding.
        var granted: Int?
        /// The source finished and this side's END is queued.
        var ended = false
        /// How far the source last reported reading it.
        var progress = ItemServeProgress.none
    }

    private var pulls: [Pull] = []

    /// The far side opened a pull: serve it when it names a representation of an open offer, RESET otherwise.
    mutating func opened(
        _ id: ItemPullID, _ request: PullRequest, offers: ItemOfferRegistry, connection: inout Connection,
        outbox: inout [ItemTransferOutput]
    ) {
        switch offers.localRepresentation(request) {
        case .failure(let error):
            connection.reset(id.stream, error)
        case .success(let (feature, representation)):
            pulls.append(Pull(id: id, feature: feature, request: request))
            outbox.append(.source(.serve(id, feature, request, representation)))
            serve(id.stream, connection: &connection, outbox: &outbox)
        }
    }

    /// Asks the source for the next read once the stream can take a worthwhile one.
    mutating func serve(_ stream: StreamID, connection: inout Connection, outbox: inout [ItemTransferOutput]) {
        guard let index = pulls.firstIndex(where: { $0.id.stream == stream }), !pulls[index].ended,
            pulls[index].granted == nil, connection.canQueue(on: stream)
        else { return }
        guard connection.writableData(stream) >= Limits.writableLowWater else { return }
        let grant = connection.reserveRawData(WireConstants.maxRawDataPayload, on: stream)
        pulls[index].granted = grant
        outbox.append(.source(.read(pulls[index].id, maxBytes: grant)))
    }

    /// The source's answer to the outstanding read. Bytes no read asked for, more than it granted, or none
    /// at all are the source's fault: the pull is RESET `READ_FAILED` rather than sent short or long.
    mutating func handle(
        _ input: ItemSourceInput, generation: ConnectionGeneration, connection: inout Connection,
        outbox: inout [ItemTransferOutput], diagnostics: inout [Diagnostic]
    ) {
        switch input {
        case .bytes(let id, let data, let progress):
            guard let index = index(id, generation), !pulls[index].ended, connection.canQueue(on: id.stream) else {
                return
            }
            guard let granted = pulls[index].granted else {
                return sourceFailed(
                    id, "the item source sent \(data.count) bytes no read asked for", &connection, &diagnostics)
            }
            pulls[index].granted = nil
            guard !data.isEmpty, data.count <= granted else {
                return sourceFailed(
                    id, "the item source returned \(data.count) bytes for a \(granted)-byte read", &connection,
                    &diagnostics)
            }
            connection.send(reserved: data, on: id.stream)
            if progress != pulls[index].progress {
                pulls[index].progress = progress
                let pull = pulls[index]
                outbox.append(.event(.serveAdvanced(pull.feature, id, pull.request, progress)))
            }
            serve(id.stream, connection: &connection, outbox: &outbox)
        case .finished(let id):
            guard let index = index(id, generation), !pulls[index].ended, connection.canQueue(on: id.stream) else {
                return
            }
            guard pulls[index].granted != nil else {
                return sourceFailed(id, "the item source finished with no read outstanding", &connection, &diagnostics)
            }
            pulls[index].granted = nil
            pulls[index].ended = true
            connection.releaseReservation(on: id.stream)
            connection.end(id.stream, body: Data())
        case .failed(let id, let error):
            guard let index = index(id, generation), !pulls[index].ended, connection.canReset(id.stream) else {
                return
            }
            connection.reset(id.stream, error)
        }
    }

    /// The registry changed: a pull of an offer no longer open is stale, unless this side has sent all of it.
    mutating func offersChanged(_ offers: ItemOfferRegistry, connection: inout Connection) {
        let open = offers.localTokens
        for pull in pulls
        where !open.contains(pull.request.token) && !pull.ended && connection.canReset(pull.id.stream) {
            connection.reset(pull.id.stream, WireError(.itemOfferStale))
        }
    }

    mutating func closed(_ stream: StreamID, _ closure: StreamClosure, outbox: inout [ItemTransferOutput]) {
        guard let index = pulls.firstIndex(where: { $0.id.stream == stream }) else { return }
        let pull = pulls.remove(at: index)
        outbox.append(.source(.release(pull.id)))
        outbox.append(.event(.serveEnded(pull.feature, pull.id, pull.request, Self.result(closure))))
    }

    /// The puller's `PullOutcome` when it ENDed; otherwise how the stream closed.
    private static func result(_ closure: StreamClosure) -> ItemServeResult {
        guard case .completed(let body) = closure else { return .closed(closure) }
        guard let outcome = try? Kernova_V2_PullOutcome(serializedBytes: body) else {
            return .failed(WireError(.malformedMessage, debugDetail: "a PullOutcome that does not decode"))
        }
        return outcome.kind == .landed ? .landed : .failed(WireError(received: outcome.error))
    }

    private func index(_ id: ItemPullID, _ generation: ConnectionGeneration) -> Int? {
        guard id.generation == generation else { return nil }
        return pulls.firstIndex { $0.id == id }
    }

    private func sourceFailed(
        _ id: ItemPullID, _ detail: String, _ connection: inout Connection, _ diagnostics: inout [Diagnostic]
    ) {
        diagnostics.append(.localFault(detail))
        if connection.canReset(id.stream) { connection.reset(id.stream, WireError(.readFailed, debugDetail: detail)) }
    }
}

/// The pulling side of ITEM_PULL: opens a pull of the far side's open offer, hands the container's bytes to
/// its sink as they arrive, and asks it to finish at the far side's END. A verified container is committed at
/// once, and the pull ENDs with the sink's publish report as a `PullOutcome`; a container the sink refused
/// ENDs FAILED with its code. A sink refusal before the END RESETs the pull with the sink's code, and so does
/// the end of the offer it names, with `ITEM_OFFER_STALE`, until the pull is committed: nothing withdraws a
/// commit. A pull's stream closing before its commit has its sink `.abort` it. A pull exists from its `.pulled`
/// success until its stream has closed and its sink has answered its `.commit` or `.abort`. It emits a
/// `.pullAdvanced` for each change in how far the sink reports landing it before that answer, and one
/// `.pullEnded`, on the answer.
///
/// A pull asked for while every one of the connection's 64 stream slots is held waits, in the order asked,
/// for a slot to free; its `.pulled` answer comes when it opens, or refuses it when its offer ends first or
/// the connection refuses the open for another reason. One still waiting when the connection ends is never
/// answered.
struct ItemPullClient: Sendable {
    private enum Sink: Sendable, Equatable {
        /// Container bytes are arriving.
        case receiving
        /// The far side ended; the sink was asked to finish.
        case finishing
        /// The sink verified the container and was told to commit it; its report is owed.
        case publishing
        /// The sink reported its publish, and the pull ended.
        case reported
        /// The sink refused it.
        case refused(WireError)
        /// The stream closed uncommitted, and the sink was told to abort it; the pull ends `result` on its
        /// report.
        case aborting(result: ItemPullResult)
    }

    private struct Pull: Sendable {
        var id: ItemPullID
        var feature: FeatureID
        var token: Data
        var sink: Sink = .receiving
        /// How far the sink last reported landing it.
        var landing = ItemLandingProgress.none
        /// The stream closed while the sink was publishing.
        var streamClosed = false

        /// Whether the sink was told to commit it: nothing withdraws that.
        var isCommitted: Bool { sink == .publishing || sink == .reported }

        /// Whether the sink was told to commit or abort it and has not answered.
        var awaitsSink: Bool {
            switch sink {
            case .publishing, .aborting: true
            case .receiving, .finishing, .reported, .refused: false
            }
        }
    }

    /// A pull asked for while no stream slot was free, waiting for one.
    private struct Waiting: Sendable {
        var request: ItemRequestID
        var order: ItemPullOrder
    }

    private var pulls: [Pull] = []
    /// The pulls waiting for a stream slot, in the order asked.
    private var waiting: Deque<Waiting> = []

    /// Whether a pull's sink still owes its answer to a `.commit` or an `.abort`.
    var hasLandingsInFlight: Bool { pulls.contains(where: \.awaitsSink) }

    /// Opens a pull as `order` says, answering `request` now — or, while every stream slot is held, once a
    /// slot frees for it (`admitWaiting`).
    mutating func pull(
        _ request: ItemRequestID, _ order: ItemPullOrder, offers: ItemOfferRegistry,
        generation: ConnectionGeneration, connection: inout Connection, outbox: inout [ItemTransferOutput]
    ) {
        if case .failure(let error) = Self.representation(order, offers) {
            return outbox.append(.reply(request, .pulled(.failure(error))))
        }
        waiting.append(Waiting(request: request, order: order))
        admitWaiting(offers: offers, generation: generation, connection: &connection, outbox: &outbox)
    }

    /// Opens the waiting pulls, oldest first, while the connection has a stream slot for each; a waiting pull
    /// the connection refuses for any other reason is answered with that refusal.
    mutating func admitWaiting(
        offers: ItemOfferRegistry, generation: ConnectionGeneration, connection: inout Connection,
        outbox: inout [ItemTransferOutput]
    ) {
        let kind: StreamKind = connection.role == .host ? .itemPullByHost : .itemPullByPeer
        while let next = waiting.first {
            if let refusal = connection.openRefusal(kind) {
                guard refusal.code != .tooManyStreams else { return }
                waiting.removeFirst()
                outbox.append(.reply(next.request, .pulled(.failure(refusal))))
                continue
            }
            waiting.removeFirst()
            let representation: Representation
            let feature: FeatureID
            switch Self.representation(next.order, offers) {
            case .failure(let error):
                outbox.append(.reply(next.request, .pulled(.failure(error))))
                continue
            case .success(let named):
                (feature, representation) = named
            }
            let stream = connection.open(kind, body: next.order.request.encoded)
            guard stream != .session else {
                outbox.append(
                    .reply(next.request, .pulled(.failure(WireError(.internal, debugDetail: "the open failed")))))
                continue
            }
            let id = ItemPullID(generation: generation, stream: stream)
            pulls.append(Pull(id: id, feature: feature, token: next.order.request.token))
            outbox.append(.reply(next.request, .pulled(.success(id))))
            outbox.append(.sink(.begin(id, next.order, representation)))
        }
    }

    /// The representation `order` pulls and its offer's feature, or why it cannot be pulled.
    private static func representation(
        _ order: ItemPullOrder, _ offers: ItemOfferRegistry
    ) -> Result<(FeatureID, Representation), WireError> {
        offers.remoteRepresentation(order.request).flatMap { feature, representation in
            guard order.landing.takes(representation.storage) else {
                return .failure(
                    WireError(
                        .internal,
                        debugDetail: "a \(order.landing) landing for a \(representation.storage) representation"))
            }
            return .success((feature, representation))
        }
    }

    /// The registry changed: a pull of an offer no longer open ends `ITEM_OFFER_STALE`, uncommitted, and one
    /// waiting for a slot is refused it.
    mutating func offersChanged(
        _ offers: ItemOfferRegistry, connection: inout Connection, outbox: inout [ItemTransferOutput]
    ) {
        let open = offers.remoteTokens
        for pull in pulls where !open.contains(pull.token) && !pull.isCommitted && connection.canReset(pull.id.stream) {
            connection.reset(pull.id.stream, WireError(.itemOfferStale))
        }
        waiting.removeAll { pull in
            guard !open.contains(pull.order.request.token) else { return false }
            outbox.append(.reply(pull.request, .pulled(.failure(WireError(.itemOfferStale)))))
            return true
        }
    }

    mutating func cancel(_ stream: StreamID, connection: inout Connection) {
        guard let pull = pulls.first(where: { $0.id.stream == stream }), !pull.isCommitted,
            connection.canReset(stream)
        else { return }
        connection.reset(stream, WireError(.cancelled))
    }

    mutating func data(_ stream: StreamID, _ bytes: Data, outbox: inout [ItemTransferOutput]) {
        guard let pull = pulls.first(where: { $0.id.stream == stream }), pull.sink == .receiving else { return }
        outbox.append(.sink(.bytes(pull.id, bytes)))
    }

    mutating func remoteEnded(_ stream: StreamID, outbox: inout [ItemTransferOutput]) {
        guard let index = pulls.firstIndex(where: { $0.id.stream == stream }), pulls[index].sink == .receiving else {
            return
        }
        pulls[index].sink = .finishing
        outbox.append(.sink(.finish(pulls[index].id)))
    }

    mutating func handle(
        _ input: ItemSinkInput, generation: ConnectionGeneration, connection: inout Connection,
        outbox: inout [ItemTransferOutput], diagnostics: inout [Diagnostic]
    ) {
        switch input {
        case .consumed(let id, let count, let landing):
            guard let index = unaborted(id, generation) else { return }
            connection.consumed(count, on: id.stream)
            guard landing != pulls[index].landing else { return }
            pulls[index].landing = landing
            outbox.append(.event(.pullAdvanced(pulls[index].feature, id, landing)))
        case .verified(let id):
            guard let index = unaborted(id, generation) else { return }
            guard pulls[index].sink == .finishing else {
                return diagnostics.append(.localFault("the item sink verified a pull it was not asked to finish"))
            }
            pulls[index].sink = .publishing
            outbox.append(.sink(.commit(id)))
        case .refused(let id, let error):
            guard let index = unaborted(id, generation) else { return }
            switch pulls[index].sink {
            case .receiving:
                pulls[index].sink = .refused(error)
                if connection.canReset(id.stream) { connection.reset(id.stream, error) }
            case .finishing:
                pulls[index].sink = .refused(error)
                end(id.stream, Self.outcome(error), &connection)
            case .publishing, .reported, .refused, .aborting:
                diagnostics.append(.localFault("the item sink refused a pull it already settled"))
            }
        case .published(let id, let item):
            reported(id, .landed(item), generation, &connection, &outbox, &diagnostics)
        case .publishFailed(let id, let error):
            reported(id, .failed(error), generation, &connection, &outbox, &diagnostics)
        case .aborted(let id):
            guard let index = index(id, generation) else { return }
            guard case .aborting(let result) = pulls[index].sink else {
                return diagnostics.append(.localFault("the item sink reported an abort it was not asked for"))
            }
            let pull = pulls.remove(at: index)
            outbox.append(.event(.pullEnded(pull.feature, pull.id, result)))
        }
    }

    /// The sink's publish report: the pull ENDs with it as its outcome while its stream is open, and ends.
    private mutating func reported(
        _ id: ItemPullID, _ result: ItemPullResult, _ generation: ConnectionGeneration, _ connection: inout Connection,
        _ outbox: inout [ItemTransferOutput], _ diagnostics: inout [Diagnostic]
    ) {
        guard let index = index(id, generation) else { return }
        guard pulls[index].sink == .publishing else {
            return diagnostics.append(.localFault("the item sink reported a publish it was not asked for"))
        }
        let feature = pulls[index].feature
        if pulls[index].streamClosed {
            pulls.remove(at: index)
        } else {
            pulls[index].sink = .reported
            let error: WireError? = if case .failed(let error) = result { error } else { nil }
            end(id.stream, Self.outcome(error), &connection)
        }
        outbox.append(.event(.pullEnded(feature, id, result)))
    }

    mutating func closed(_ stream: StreamID, _ closure: StreamClosure, outbox: inout [ItemTransferOutput]) {
        guard let index = pulls.firstIndex(where: { $0.id.stream == stream }) else { return }
        let result: ItemPullResult
        switch pulls[index].sink {
        case .publishing:
            // Its end waits for the sink's report.
            pulls[index].streamClosed = true
            return
        case .reported:
            pulls.remove(at: index)
            return
        case .refused(let error):
            result = .failed(error)
        case .receiving, .finishing:
            result = .closed(closure)
        case .aborting:
            // A stream closes once.
            return
        }
        pulls[index].sink = .aborting(result: result)
        outbox.append(.sink(.abort(pulls[index].id)))
    }

    private func index(_ id: ItemPullID, _ generation: ConnectionGeneration) -> Int? {
        guard id.generation == generation else { return nil }
        return pulls.firstIndex { $0.id == id }
    }

    /// The pull `id` names unless its sink was told to abort it: a report the sink made of work queued before
    /// the abort says nothing about it.
    private func unaborted(_ id: ItemPullID, _ generation: ConnectionGeneration) -> Int? {
        guard let index = index(id, generation) else { return nil }
        if case .aborting = pulls[index].sink { return nil }
        return index
    }

    private func end(_ stream: StreamID, _ outcome: Data, _ connection: inout Connection) {
        guard connection.canQueue(on: stream) else { return }
        connection.end(stream, body: outcome)
    }

    /// A `PullOutcome`: LANDED, or FAILED with `error`.
    private static func outcome(_ error: WireError?) -> Data {
        var outcome = Kernova_V2_PullOutcome()
        outcome.kind = error == nil ? .landed : .failed
        if let error { outcome.error = error.proto }
        return outcome.encoded
    }
}
