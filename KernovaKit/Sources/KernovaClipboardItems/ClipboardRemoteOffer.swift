#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaFileTree
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaTransferProgress
import KernovaWire

/// The far side's clipboard offer as this side received it, its items read whole, and the pulls that land its
/// representations here: each in a fresh directory of this side's clipboard staging, a FILE or FOLDER under the
/// name the offer gives it, an INLINE one as a file of its bytes, served mapped — but a concealed offer's INLINE
/// one in memory, within the paste ceiling, since staging persists and a password must reach no disk.
///
/// A representation is pulled once and kept for every later ask whose limit admits it, so a paste served before
/// the offer ended still serves after — but an owned pull (``pullOwned(item:representation:arrival:ended:)``) stands
/// apart: nothing joins it, nothing else is answered from what it lands, and what it lands goes when its caller lets
/// go of it. Its pulls together land no more than the paste ceiling as it stands when each lands: one budget the sink
/// charges each landed byte to, which is also the room its write is planned within (``pasteRoom``). Ending the offer
/// here fails everyone waiting on a pull and cancels every pull still running — but letting the offer go leaves them
/// to end as the offer does on both sides, `ITEM_OFFER_STALE`: this side cancels a pull only when its asker stopped.
///
/// Given readouts — at the host, which shows every transfer of a VM's clipboard — its pulls report as a paste, on one
/// readout per run of them
/// (``TransferReadouts/beginPull(unit:expectedBytes:name:concealed:on:as:direction:unlanded:onCancelRequested:)``).
/// A pull that fails records its failure there, so the run ends failed — but one that ended only because the offer
/// did leaves the run to the offer's end here (``close(_:)``), which says why. The readout's Cancel spends the offer:
/// it ends the run and closes the offer in one step under the lock every pull starts under, so no later ask pulls
/// anything; the pulls in flight are cancelled, and the side's exchange lets the offer go
/// (``ClipboardItemExchange/RemoteEnding/cancelledHere``). Without readouts its pulls report nowhere, and nothing
/// cancels them but the offer's end.
///
/// Safe from any thread: a paste asks on whatever thread its platform's clipboard asks on, and a pull ends on the
/// connection's queue, so neither waits for the main actor.
final class ClipboardRemoteOffer: ClipboardItemPulling, Sendable {
    /// The 16 bytes naming the offer.
    let token: Data
    /// The far side marked the content concealed.
    let concealed: Bool
    /// The items, in the order the offer sent them.
    let items: [OfferedItem]

    private let link: any ClipboardItemLink
    private let staging: ClipboardFileStaging
    private let generation: UInt64
    /// What every pull of the offer lands against.
    private let budget: ByteBudget
    private let registry: ClipboardPullRegistry
    private let logger: KernovaLogger
    private let readouts: TransferReadouts?
    private let landed: @Sendable () -> Void
    private let cancelled: @MainActor @Sendable (ClipboardRemoteOffer) -> Void
    private let state = Locked(State())

    /// Where a pull landed a representation: a file or folder in staging, or a concealed offer's INLINE bytes
    /// in memory.
    private enum Content: Sendable {
        case staged(URL)
        case memory(Data)

        /// The file or folder; nil for bytes in memory, which no FILE or FOLDER ask takes.
        var url: URL? {
            if case .staged(let url) = self { url } else { nil }
        }

        /// The bytes, the staged file's mapped.
        var bytes: Data? {
            switch self {
            // Not `.mappedIfSafe`, which swift-foundation reads into memory outside Darwin
            // (`shouldMapFileDescriptor` in `Data+Reading.swift`, swift-6.4.3-RELEASE).
            case .staged(let url): try? Data(contentsOf: url, options: .alwaysMapped)
            case .memory(let data): data
            }
        }
    }

    /// What a pull landed, and an INLINE representation's byte count.
    private struct Landed {
        var content: Content
        /// Nil for a FILE or FOLDER, which every ask admits: each is charged once to the offer's one budget.
        var byteCount: UInt64?

        /// Whether an ask taking at most `ceiling` bytes — nil for a FILE or FOLDER ask — takes it.
        func admitted(by ceiling: UInt64?) -> Bool {
            guard let ceiling, let byteCount else { return true }
            return byteCount <= ceiling
        }
    }

    /// One ask of a representation: the most bytes it takes, nil for a FILE or FOLDER ask, and its completion.
    private struct Ask {
        var ceiling: UInt64?
        var completion: @Sendable (Content?) -> Void
    }

    /// The pull of a representation in flight, and every ask waiting on it.
    private struct Pulling {
        /// Tells this pull from a later one of the same representation.
        var attempt: UInt64
        /// An INLINE pull's byte ceiling; nil for a FILE or FOLDER pull, which the offer's budget bounds.
        var ceiling: UInt64?
        /// Its id, once the connection opened it.
        var id: ItemPullID?
        var asks: [Ask]
    }

    /// A pull the connection opened, until its end arrives.
    private struct Opened {
        var key: OfferedRepresentation
        var attempt: UInt64
        /// Where it lands in staging; nil for a pull landing in memory.
        var directory: URL?
        var isInline: Bool
        /// The number of the owned pull it is (``Owned``); nil for one every ask shares.
        var owned: UInt64? = nil
    }

    /// An owned pull its caller has not let go of: in flight until its end, then landed until its caller lets go.
    private struct Owned {
        var key: OfferedRepresentation
        /// Its id, once the connection opened it.
        var id: ItemPullID?
        /// The directory of its own in staging it lands in.
        var directory: URL
        /// Hears its end once; nil once it has.
        var ended: (@Sendable (URL?) -> Void)?
    }

    /// Whether the offer's pulls may start, and what ends their run.
    private enum Standing {
        /// Pulls start, and their run ends at its idle gap.
        case open
        /// A pull ended only because the offer did (``ClipboardOfferCut/endedWithOffer(_:)``): nothing more is
        /// pulled, and the offer's end here, still to come, decides how the run ends (``close(_:)``).
        case ending
        /// Ended here — released, the far side ended the offer, or a Cancel spent it: nothing more is pulled.
        case closed
    }

    private struct State {
        var landed: [OfferedRepresentation: Landed] = [:]
        var pulling: [OfferedRepresentation: Pulling] = [:]
        var opened: [ItemPullID: Opened] = [:]
        /// Each owned pull its caller has not let go of, by its number.
        var owned: [UInt64: Owned] = [:]
        var nextAttempt: UInt64 = 0
        var standing = Standing.open
        /// The readout of the run of pulls under way, or of the last one; nil once this side let a run in flight go.
        var readout: ClipboardTransferOperation?
    }

    init(
        header: ItemSetHeaderValue, items: [OfferedItem], link: any ClipboardItemLink, staging: ClipboardFileStaging,
        generation: UInt64, ceiling: @escaping @Sendable () -> UInt64, registry: ClipboardPullRegistry,
        logger: KernovaLogger, readouts: TransferReadouts?, landed: @escaping @Sendable () -> Void,
        cancelled: @escaping @MainActor @Sendable (ClipboardRemoteOffer) -> Void
    ) {
        token = header.token
        concealed = header.concealed
        self.items = items
        self.link = link
        self.staging = staging
        self.generation = generation
        budget = ByteBudget(limit: ceiling)
        self.registry = registry
        self.logger = logger
        self.readouts = readouts
        self.landed = landed
        self.cancelled = cancelled
    }

    /// The paste ceiling as it stands now, and the bytes the offer's pulls may still land under it — that ceiling,
    /// less what they landed — from one read of the ceiling.
    var pasteRoom: (ceiling: UInt64, bytes: UInt64) {
        let standing = budget.standing
        return (standing.limit, standing.remaining)
    }

    // MARK: ClipboardItemPulling

    var stagingRoot: ProcessStagingRoot { staging.stagingRoot }

    /// The bytes of INLINE representation `representation` of item `item`, under the paste ceiling.
    func pullBytes(item: Int, representation: Int, completion: @escaping @Sendable (Data?) -> Void) {
        ask(OfferedRepresentation(item: item, representation: representation), ceiling: budget.limit) {
            completion($0?.bytes)
        }
    }

    /// The file or folder FILE or FOLDER representation `representation` of item `item` landed at, its bytes
    /// charged to the offer's budget.
    func pullFile(item: Int, representation: Int, completion: @escaping @Sendable (URL?) -> Void) {
        ask(OfferedRepresentation(item: item, representation: representation), ceiling: nil) { completion($0?.url) }
    }

    /// Pulls FILE or FOLDER representation `representation` of item `item` into a directory of its own, charged to
    /// the offer's budget, which no other ask joins: a FILE handed to `arrival` as it lands, when one is given.
    /// `ended` hears, once, where it landed or nil — unless the caller let go of the pull first.
    func pullOwned(
        item: Int, representation: Int, arrival: ItemArrival?, ended: @escaping @Sendable (URL?) -> Void
    ) -> any ClipboardOwnedPull {
        let key = OfferedRepresentation(item: item, representation: representation)
        guard items.indices.contains(key.item), items[key.item].representations.indices.contains(key.representation)
        else {
            ended(nil)
            return OwnedPull(offer: nil, number: 0)
        }
        let representation = items[key.item].representations[key.representation]
        let directory: URL
        do {
            guard representation.isFileOrFolder else { throw WireError(.itemRepresentationUnavailable) }
            directory = try staging.reserveScratchDirectory(generation: generation)
        } catch {
            logger.log(.error, "Cannot land a clipboard pull: \(String(describing: error), privacy: .public)")
            ended(nil)
            return OwnedPull(offer: nil, number: 0)
        }
        let number = state.withLock { state -> UInt64? in
            guard state.standing == .open else { return nil }
            began(key, in: &state)
            let number = state.nextAttempt
            state.nextAttempt += 1
            state.owned[number] = Owned(key: key, directory: directory, ended: ended)
            return number
        }
        guard let number else {
            ProcessStagingRoot.discard(directory)
            ended(nil)
            return OwnedPull(offer: nil, number: 0)
        }
        let order: ItemPullOrder
        do {
            let pulled = try link.order(
                token: token, item: UInt32(key.item), representation: UInt32(key.representation),
                byteCeiling: budget.remaining,
                landing: .staged(directory: directory.path, name: .exactly(representation.name)),
                budget: budget)
            order = arrival.map { pulled.handingOver(to: $0) } ?? pulled
        } catch {
            logger.log(.error, "Cannot land a clipboard pull: \(String(describing: error), privacy: .public)")
            settleOwned(number, failedWith: error, directory: directory)
            return OwnedPull(offer: self, number: number)
        }
        link.pullItem(order) { [self] result in
            switch result {
            case .success(let id):
                let held = state.withLock { state -> Bool in
                    state.opened[id] = Opened(
                        key: key, attempt: number, directory: directory, isInline: false, owned: number)
                    guard state.owned[number] != nil else { return false }
                    state.owned[number]?.id = id
                    return true
                }
                registry.register(id, self)
                // Let go of before it opened: it ends cancelled, and its end removes what it landed.
                if !held { link.cancelPull(id) }
            case .failure(let error):
                logger.log(.notice, "A clipboard pull did not open: \(String(describing: error), privacy: .public)")
                settleOwned(number, failedWith: error, directory: directory)
            }
        }
        return OwnedPull(offer: self, number: number)
    }

    /// The caller of owned pull `number` lets go of it: what it landed goes now; one still in flight is cancelled
    /// when `cancelling`, and otherwise left to end as the offer does, and its end removes what it lands.
    fileprivate func letGo(_ number: UInt64, cancelling: Bool) {
        guard let owned = state.withLock({ $0.owned.removeValue(forKey: number) }) else { return }
        guard owned.ended == nil else {
            if cancelling, let id = owned.id { link.cancelPull(id) }
            return
        }
        ProcessStagingRoot.discard(owned.directory)
    }

    /// Owned pull `number` landed nothing, failing with `error`: its caller hears nil, unless it let go first, and its
    /// directory goes.
    private func settleOwned(_ number: UInt64, failedWith error: WireError, directory: URL?) {
        let (owned, readout, idles) = state.withLock { state -> (Owned?, ClipboardTransferOperation?, Bool) in
            guard let owned = state.owned.removeValue(forKey: number) else { return (nil, nil, false) }
            let readout = state.readout
            if ClipboardOfferCut.endedWithOffer(error) {
                if state.standing == .open { state.standing = .ending }
            } else if error.code != .cancelled {
                readout?.recordShortfall(
                    ClipboardTransferFailure(pullEndedWith: error, fileCount: nil, limitBytes: budget.limit))
            }
            readout?.unitEnded(id: owned.key.unit, succeeded: false)
            return (owned, readout, state.standing == .open)
        }
        if let place = owned?.directory ?? directory { ProcessStagingRoot.discard(place) }
        if idles { readout?.finishWhenIdle() }
        owned?.ended?(nil)
    }

    /// Owned pull `number`, opened as `opened`, ended with `result`: its caller hears where it landed, or nil; what
    /// it landed goes at once when its caller let go of it first.
    private func endedOwned(_ number: UInt64, _ opened: Opened, _ result: ItemPullResult) {
        guard case .landed(.named(let name)) = result, let directory = opened.directory else {
            let error = result.error ?? WireError(.internal, debugDetail: "it landed nothing this side can serve")
            return settleOwned(number, failedWith: error, directory: opened.directory)
        }
        let url = directory.appendingPathComponent(String(decoding: name, as: UTF8.self))
        let (ended, readout, idles) = state.withLock {
            state -> ((@Sendable (URL?) -> Void)?, ClipboardTransferOperation?, Bool) in
            let ended = state.owned[number]?.ended
            state.owned[number]?.ended = nil
            return (ended, state.readout, state.standing == .open)
        }
        readout?.unitEnded(id: opened.key.unit, succeeded: ended != nil)
        guard let ended else { return ProcessStagingRoot.discard(directory) }
        self.landed()
        if idles { readout?.finishWhenIdle() }
        ended(url)
    }

    // MARK: Lifecycle

    /// Ends the offer here: what landed stays servable, nothing more is pulled, every pull in flight is
    /// cancelled, and everyone waiting on one hears nil now. A run it cuts short — one with pulls in flight, or one a
    /// pull ended because the offer did — ends as `cut` says.
    func close(_ cut: ClipboardOfferCut) {
        close(cut, cancellingPulls: true)
    }

    /// Ends the offer here as ``close(_:)`` says, cancelling the pulls in flight only when `cancellingPulls`.
    private func close(_ cut: ClipboardOfferCut, cancellingPulls: Bool) {
        let (stopped, ending) = state.withLock {
            state -> (Stopped, (ClipboardTransferOperation, ClipboardTransferOperation.Terminal)?) in
            let ownedInFlight = state.owned.values.contains { $0.ended != nil }
            let cutShort = state.standing == .ending || !state.pulling.isEmpty || ownedInFlight
            let stopped = Self.cut(&state)
            guard cutShort, let readout = state.readout else { return (stopped, nil) }
            guard let terminal = cut.terminal(of: readout) else {
                // The readout retires unreported (`ClipboardTransferOperation`'s deinit).
                state.readout = nil
                return (stopped, nil)
            }
            return (stopped, (readout, terminal))
        }
        if let (readout, terminal) = ending { readout.finish(terminal) }
        stop(stopped, cancelling: cancellingPulls)
    }

    /// The pulls in flight a close took from the offer: those its asks share, and the owned ones.
    private struct Stopped {
        var shared: [Pulling]
        var owned: [Owned]
    }

    /// Closes the offer in `state`, taking from it every pull in flight; an owned one's end then removes what it
    /// lands.
    private static func cut(_ state: inout State) -> Stopped {
        state.standing = .closed
        defer { state.pulling = [:] }
        let owned = state.owned.filter { $0.value.ended != nil }
        for number in owned.keys { state.owned[number] = nil }
        return Stopped(shared: Array(state.pulling.values), owned: Array(owned.values))
    }

    /// Cancels the pulls `cut` took from the offer when `cancelling`, and answers everyone waiting on one nil.
    private func stop(_ cut: Stopped, cancelling: Bool) {
        if cancelling {
            for id in cut.shared.compactMap(\.id) + cut.owned.compactMap(\.id) { link.cancelPull(id) }
        }
        for ask in cut.shared.flatMap(\.asks) { ask.completion(nil) }
        for owned in cut.owned { owned.ended?(nil) }
    }

    /// Tells the far side, over the connection the offer arrived on, that this side pulls nothing more of it, then
    /// ends the offer here as ``close(_:)`` does — but for its pulls in flight, which end as the offer does.
    func release(_ cut: ClipboardOfferCut) {
        link.releaseOffer(token)
        close(cut, cancellingPulls: false)
    }

    /// The pull `id` of this offer landed further, as `landing` says.
    func advanced(_ id: ItemPullID, _ landing: ItemLandingProgress) {
        guard let (key, readout) = state.withLock({ state in state.opened[id].map { ($0.key, state.readout) } }),
            let readout
        else { return }
        readout.unitProgressed(id: key.unit, landed: landing.landed, declared: landing.declared)
    }

    /// The pull `id` of this offer ended with `result`. What it landed is kept even once the offer is closed.
    func ended(_ id: ItemPullID, _ result: ItemPullResult) {
        guard let opened = state.withLock({ $0.opened.removeValue(forKey: id) }) else { return }
        if let number = opened.owned { return endedOwned(number, opened, result) }
        var landed: Landed?
        switch result {
        case .landed(.named(let name)):
            guard let directory = opened.directory else { break }
            let url = directory.appendingPathComponent(String(decoding: name, as: UTF8.self))
            if !opened.isInline {
                landed = Landed(content: .staged(url))
            } else if let size = Self.size(ofFile: name, in: directory) {
                landed = Landed(content: .staged(url), byteCount: size)
            }
        case .landed(.inline(let data)):
            if opened.directory == nil { landed = Landed(content: .memory(data), byteCount: UInt64(data.count)) }
        case .failed, .closed:
            break
        }
        guard let landed else {
            logger.log(
                .notice, "A clipboard pull ended without landing: \(String(describing: result), privacy: .public)")
            let error = result.error ?? WireError(.internal, debugDetail: "it landed nothing this side can serve")
            return settle(opened.key, opened.attempt, failedWith: error)
        }
        self.landed()
        let (asks, readout, idles) = state.withLock { state -> ([Ask], ClipboardTransferOperation?, Bool) in
            state.landed[opened.key] = landed
            let idles = state.standing == .open
            guard state.pulling[opened.key]?.attempt == opened.attempt else { return ([], state.readout, idles) }
            return (state.pulling.removeValue(forKey: opened.key)?.asks ?? [], state.readout, idles)
        }
        readout?.unitEnded(id: opened.key.unit, succeeded: true)
        if idles { readout?.finishWhenIdle() }
        for ask in asks { ask.completion(landed.admitted(by: ask.ceiling) ? landed.content : nil) }
    }

    // MARK: Pulling

    /// Answers `completion` from what landed, or joins or starts the pull of `key`.
    private func ask(
        _ key: OfferedRepresentation, ceiling: UInt64?, _ completion: @escaping @Sendable (Content?) -> Void
    ) {
        enum Next {
            case answer(Content?)
            case joined
            case start(attempt: UInt64, ceiling: UInt64?)
        }
        guard items.indices.contains(key.item), items[key.item].representations.indices.contains(key.representation)
        else { return completion(nil) }
        let isInline = items[key.item].representations[key.representation].storage == .inline
        let ask = Ask(ceiling: isInline ? ceiling ?? 0 : nil, completion: completion)
        let next = state.withLock { state -> Next in
            if let landed = state.landed[key] {
                return .answer(landed.admitted(by: ask.ceiling) ? landed.content : nil)
            }
            if state.pulling[key] != nil {
                state.pulling[key]?.asks.append(ask)
                return .joined
            }
            guard state.standing == .open else { return .answer(nil) }
            began(key, in: &state)
            let attempt = state.nextAttempt
            state.nextAttempt += 1
            state.pulling[key] = Pulling(attempt: attempt, ceiling: ask.ceiling, asks: [ask])
            return .start(attempt: attempt, ceiling: ask.ceiling)
        }
        switch next {
        case .answer(let content): completion(content)
        case .joined: break
        case .start(let attempt, let ceiling): start(key, attempt, ceiling: ceiling)
        }
    }

    /// Begins `key`'s unit on the offer's run of pulls, given readouts. A Cancel or the offer's end ends a run only
    /// in the step that closes the offer, and no pull starts on an offer that is not open.
    ///
    /// A run a file starts is floored at every file the offer has yet to land — each item's FILE or FOLDER
    /// representation, the one a paste of its file URL pulls; a run an INLINE representation starts, at nothing.
    private func began(_ key: OfferedRepresentation, in state: inout State) {
        guard let readouts else { return }
        let representation = items[key.item].representations[key.representation]
        let isFile = representation.isFileOrFolder
        let landed = state.landed
        let items = items
        readouts.beginPull(
            unit: key.unit, expectedBytes: representation.sizeEstimate,
            name: isFile ? String(decoding: representation.name, as: UTF8.self) : nil, concealed: concealed,
            on: &state.readout, as: .paste, direction: .inbound,
            unlanded: { isFile ? items.unlandedFileEstimates { landed[$0] != nil } : [] },
            onCancelRequested: { [weak self] in self?.cancel($0) ?? false })
    }

    /// A Cancel on `readout`, committed under the lock every pull starts under: while `readout` is the offer's run
    /// and still live, the run ends cancelled and the offer closes in that one step, so no pull starts in between.
    /// Then the pulls in flight are cancelled, and the exchange lets the offer go. Whether it cancelled.
    @MainActor
    private func cancel(_ readout: ClipboardTransferOperation) -> Bool {
        let cut = state.withLock { state -> Stopped? in
            guard state.readout === readout, readout.endCancelledIfLive() else { return nil }
            return Self.cut(&state)
        }
        guard let cut else { return false }
        stop(cut, cancelling: true)
        cancelled(self)
        return true
    }

    /// Opens attempt `attempt` at pulling `key`, an INLINE pull no larger than `ceiling`, or settles it failed. A
    /// concealed offer's INLINE representation lands in memory: a password never reaches staging, which persists.
    private func start(_ key: OfferedRepresentation, _ attempt: UInt64, ceiling: UInt64?) {
        let representation = items[key.item].representations[key.representation]
        let isInline = representation.storage == .inline
        let directory: URL?
        let order: ItemPullOrder
        do {
            let landing: ItemLanding
            if isInline, concealed {
                directory = nil
                landing = .memory
            } else {
                let reserved = try staging.reserveScratchDirectory(generation: generation)
                directory = reserved
                landing = .staged(
                    directory: reserved.path, name: .exactly(isInline ? Self.inlineName : representation.name))
            }
            // Every landing is charged, in memory or staged: the offer's INLINE representations hold no more
            // between them than the paste ceiling, nor its files beside them.
            order = try link.order(
                token: token, item: UInt32(key.item), representation: UInt32(key.representation),
                byteCeiling: min(budget.remaining, ceiling ?? .max), landing: landing,
                budget: budget)
        } catch {
            logger.log(.error, "Cannot land a clipboard pull: \(String(describing: error), privacy: .public)")
            let landingError =
                error as? WireError ?? WireError(.writeFailed, debugDetail: "its staging: \(error)")
            return settle(key, attempt, failedWith: landingError)
        }
        link.pullItem(order) { [self] result in
            switch result {
            case .success(let id):
                let wanted = state.withLock { state -> Bool in
                    guard state.pulling[key]?.attempt == attempt else { return false }
                    state.pulling[key]?.id = id
                    state.opened[id] = Opened(key: key, attempt: attempt, directory: directory, isInline: isInline)
                    return true
                }
                guard wanted else { return link.cancelPull(id) }
                registry.register(id, self)
            case .failure(let error):
                logger.log(.notice, "A clipboard pull did not open: \(String(describing: error), privacy: .public)")
                settle(key, attempt, failedWith: error)
            }
        }
    }

    /// Attempt `attempt` at pulling `key` landed nothing, failing with `error`. A TOO_LARGE INLINE pull is pulled
    /// again, its unit starting over, for the asks that take more than it did; every other ask hears nil. A pull that
    /// ended only because the offer did leaves its run to the offer's end (``Standing/ending``); the run's readout
    /// records any other failure, over the offer's budget for a TOO_LARGE one.
    private func settle(_ key: OfferedRepresentation, _ attempt: UInt64, failedWith error: WireError) {
        let limit = budget.limit
        let (failing, retry, idle) = state.withLock {
            state -> ([Ask], (attempt: UInt64, ceiling: UInt64)?, ClipboardTransferOperation?) in
            guard let pulling = state.pulling[key], pulling.attempt == attempt else { return ([], nil, nil) }
            state.pulling[key] = nil
            let readout = state.readout
            if ClipboardOfferCut.endedWithOffer(error) {
                state.standing = .ending
                readout?.unitEnded(id: key.unit, succeeded: false)
                return (pulling.asks, nil, nil)
            }
            var failing = pulling.asks
            var retry: (attempt: UInt64, ceiling: UInt64)?
            if error.code == .tooLarge, let refused = pulling.ceiling,
                let next = pulling.asks.compactMap(\.ceiling).filter({ $0 > refused }).max()
            {
                // The attempt ends here, and the retry begins its unit again.
                readout?.unitEnded(id: key.unit, succeeded: false)
                began(key, in: &state)
                let attempt = state.nextAttempt
                state.nextAttempt += 1
                let larger = pulling.asks.filter { ($0.ceiling ?? 0) > refused }
                state.pulling[key] = Pulling(attempt: attempt, ceiling: next, asks: larger)
                retry = (attempt, next)
                failing = pulling.asks.filter { ($0.ceiling ?? 0) <= refused }
            }
            if !failing.isEmpty {
                readout?.recordShortfall(
                    ClipboardTransferFailure(pullEndedWith: error, fileCount: nil, limitBytes: limit))
            }
            if retry == nil { readout?.unitEnded(id: key.unit, succeeded: false) }
            return (failing, retry, state.standing == .open ? readout : nil)
        }
        for ask in failing { ask.completion(nil) }
        if let retry {
            start(key, retry.attempt, ceiling: retry.ceiling)
        } else {
            idle?.finishWhenIdle()
        }
    }

    /// The name an INLINE representation's file lands under, in a directory of its own.
    private static let inlineName = Data("content".utf8)

    /// The size of the regular file `name` names in `directory`; nil when it is no regular file, or cannot be read.
    private static func size(ofFile name: Data, in directory: URL) -> UInt64? {
        let fileSystem = POSIXTreeFileSystem()
        guard let opened = try? fileSystem.openLandingDirectory(Array(directory.path.utf8)) else { return nil }
        defer { fileSystem.close(opened) }
        guard let status = try? fileSystem.status(of: Array(name), in: opened), status.kind == .regular else {
            return nil
        }
        return UInt64(clamping: status.size)
    }
}

/// A caller's hold on an owned pull of a ``ClipboardRemoteOffer``.
private struct OwnedPull: ClipboardOwnedPull {
    /// The offer; nil for a pull that never began.
    let offer: ClipboardRemoteOffer?
    let number: UInt64

    func cancel() { offer?.letGo(number, cancelling: true) }
    func release() { offer?.letGo(number, cancelling: false) }
}

/// Where the host's end reports, on `reporter` under the guest's name as `peerName` gives it: the runs of the pulls
/// its pastes make of the guest's offers (``ClipboardRemoteOffer``) and of the guest's pulls of its own
/// (``ClipboardOfferServes``), each offer's named as it is made or arrives, each readout showing once it has run
/// `revealDelay` and timed on `clock`; and each refusal its events carry or the guest tells it
/// (``ClipboardHost/raise(_:over:reports:logger:)``).
public struct ClipboardEndReports {
    let reporter: ClipboardTransferReporter
    let peerName: @MainActor () -> String
    let revealDelay: TimeInterval
    let clock: any EngineClock

    public init(
        reporter: ClipboardTransferReporter, peerName: @escaping @MainActor () -> String,
        revealDelay: TimeInterval = ClipboardTransferOperation.defaultRevealDelay,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        self.reporter = reporter
        self.peerName = peerName
        self.revealDelay = revealDelay
        self.clock = clock
    }

    /// What one offer's readouts are built from: these, its far side named as it arrived.
    @MainActor
    func readouts() -> TransferReadouts {
        TransferReadouts(reporter: reporter, peerName: peerName(), revealDelay: revealDelay, clock: clock)
    }

    /// Reports a refusal raised with no transfer behind it, which ended `report`'s gesture for its failure: a gesture
    /// of its own, owed its message even when the one before raised the same.
    @MainActor
    func record(_ report: (gesture: ClipboardTransferGesture, failure: ClipboardTransferFailure)) {
        reporter.gestureBegan()
        reporter.refuse(
            ClipboardTransferRefusal(gesture: report.gesture, failure: report.failure, peerName: peerName()))
    }
}

/// Which remote offer each open pull belongs to, so a pull's progress and end reach it from the connection's
/// queue.
final class ClipboardPullRegistry: Sendable {
    private let pulls = Locked<[ItemPullID: ClipboardRemoteOffer]>([:])

    func register(_ id: ItemPullID, _ offer: ClipboardRemoteOffer) {
        pulls.withLock { $0[id] = offer }
    }

    /// Hands pull `id`'s progress to its offer.
    func advanced(_ id: ItemPullID, _ landing: ItemLandingProgress) {
        pulls.withLock { $0[id] }?.advanced(id, landing)
    }

    /// Hands pull `id`'s end to its offer.
    func ended(_ id: ItemPullID, _ result: ItemPullResult) {
        pulls.withLock { $0.removeValue(forKey: id) }?.ended(id, result)
    }
}
#endif
