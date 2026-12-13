#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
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
/// one in memory, within the paste ceiling, since a password must reach no disk.
///
/// A representation is pulled one attempt at a time, which every ask of it waits on, and what an attempt landed
/// answers every later ask whose limit admits it. Each ask holds the representation's pull (``ClipboardPullHold``):
/// once no hold waits on an attempt, it is cancelled, or left to end as the offer does, as the last hold to let go
/// says; once no hold holds what it landed, that goes, off the caller's thread. An ask that comes meanwhile waits for
/// the attempt's end, or the landing's removal, and then for the next attempt.
///
/// An ask of INLINE bytes, and a FILE hold never let go of, hold what landed for as long as the offer keeps anything:
/// while it is open here, and while a publication of it stands on this side's clipboard (``published()``), which can
/// still ask for it or name its file. Once neither holds, everything it landed goes, held or not, and what an attempt
/// still running lands goes as it lands.
///
/// Its pulls together land no more than the paste ceiling as it stands when each lands: one budget each attempt
/// charges through an account of its own, which is also the room its write is planned within (``pasteRoom``). The
/// charge returns once the attempt ended without landing — its sink is done with it by then — or once what it landed
/// is gone, so a representation holds one attempt's charge at most. Ending the offer here fails everyone waiting on
/// a pull and cancels every pull still running — but letting the offer go leaves them to end as the offer does on
/// both sides, `ITEM_OFFER_STALE`: this side cancels a pull only when what asked for it stopped asking.
///
/// Given readouts — at the host, which shows every transfer of a VM's clipboard — its pulls report as a paste, on one
/// readout per run of them
/// (``TransferReadouts/beginPull(unit:expectedBytes:name:concealed:on:as:direction:unlanded:onCancelRequested:)``).
/// A pull that fails records its failure there, so the run ends failed — but one that ended only because the offer
/// did leaves the run to the offer's end here (``close(_:)``), which says why. The readout's Cancel spends the offer:
/// it ends the run and closes the offer in one step under the lock every pull starts under, so no later ask pulls
/// anything; the pulls in flight are cancelled, and the side's exchange lets the offer go
/// (``ClipboardItemExchange/RemoteEnding/cancelledHere``). Without readouts its pulls report nowhere, and nothing
/// cancels them but the offer's end and their holds.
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

    /// A representation's pull: where its attempts stand, and the holds on it.
    private struct Pull {
        var stage = Stage.idle
        /// The holds on it not let go of.
        var holds = 0
        /// The holds still to hear how the attempt that runs, or the next one, ends, by number.
        var waiting: [UInt64: Waiter] = [:]
    }

    /// A hold still to hear how its representation's pull ends.
    private struct Waiter {
        /// The most bytes an INLINE ask takes; nil for a FILE or FOLDER hold, which the offer's budget bounds.
        var ceiling: UInt64?
        /// What the FILE an attempt it starts lands is handed to as it lands.
        var arrival: ItemArrival?
        var ended: @Sendable (Content?) -> Void
    }

    private enum Stage {
        /// No attempt runs, and nothing one landed stays.
        case idle
        /// `attempt` runs for the holds waiting on it.
        case pulling(Attempt)
        /// `attempt` runs on though no hold waits on it: cancelled when `cancelled`, else left to end as the offer
        /// does.
        case stopping(Attempt, cancelled: Bool)
        /// An attempt landed `landed`.
        case landed(Landed)
        /// What an attempt landed is going.
        case removing

        /// The attempt that runs.
        var attempt: Attempt? {
            switch self {
            case .pulling(let attempt), .stopping(let attempt, _): attempt
            case .idle, .landed, .removing: nil
            }
        }
    }

    /// One attempt at a representation, until its end arrives.
    private struct Attempt {
        var number: UInt64
        /// An INLINE attempt's byte ceiling; nil for a FILE or FOLDER one, which the offer's budget bounds.
        var ceiling: UInt64?
        /// What its landing charges.
        var account: ByteBudget.Account
        /// Its id, once the connection opened it.
        var id: ItemPullID?
    }

    /// What an attempt landed, and what it charged.
    private struct Landed {
        var content: Content
        /// An INLINE representation's byte count; nil for a FILE or FOLDER, which every ask admits.
        var byteCount: UInt64?
        var account: ByteBudget.Account
        /// The directory it landed in; nil for bytes in memory.
        var directory: URL?

        /// Whether an ask taking at most `ceiling` bytes — nil for a FILE or FOLDER ask — takes it.
        func admitted(by ceiling: UInt64?) -> Bool {
            ClipboardRemoteOffer.admits(byteCount, by: ceiling)
        }
    }

    /// Whether an ask taking at most `ceiling` bytes — nil for a FILE or FOLDER ask — takes what landed `byteCount`
    /// bytes, nil for a FILE or FOLDER.
    private static func admits(_ byteCount: UInt64?, by ceiling: UInt64?) -> Bool {
        guard let ceiling, let byteCount else { return true }
        return byteCount <= ceiling
    }

    /// An attempt the connection opened, until its end arrives.
    private struct Opened {
        var key: OfferedRepresentation
        var attempt: UInt64
        /// Where it lands in staging; nil for an attempt landing in memory.
        var directory: URL?
        var isInline: Bool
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
        var pulls: [OfferedRepresentation: Pull] = [:]
        var opened: [ItemPullID: Opened] = [:]
        /// Numbers each attempt and each hold.
        var nextNumber: UInt64 = 0
        var standing = Standing.open
        /// The publications of the offer standing on this side's clipboard.
        var publications = 0
        /// The readout of the run of pulls under way, or of the last one; nil once this side let a run in flight go.
        var readout: ClipboardTransferOperation?

        /// Whether the offer keeps what its pulls landed: it is not closed, or a publication of it stands.
        var keepsLandings: Bool { standing != .closed || publications > 0 }

        /// What every pull landed and holds still, each left going, once the offer keeps nothing.
        mutating func takeLandings() -> [(key: OfferedRepresentation, landed: Landed)] {
            guard !keepsLandings else { return [] }
            var taken: [(OfferedRepresentation, Landed)] = []
            for (key, pull) in pulls {
                guard case .landed(let landed) = pull.stage else { continue }
                pulls[key]?.stage = .removing
                taken.append((key, landed))
            }
            return taken
        }

        mutating func number() -> UInt64 {
            defer { nextNumber += 1 }
            return nextNumber
        }
    }

    init(
        header: ItemSetHeaderValue, items: [OfferedItem], link: any ClipboardItemLink, staging: ClipboardFileStaging,
        ceiling: @escaping @Sendable () -> UInt64, registry: ClipboardPullRegistry,
        logger: KernovaLogger, readouts: TransferReadouts?, landed: @escaping @Sendable () -> Void,
        cancelled: @escaping @MainActor @Sendable (ClipboardRemoteOffer) -> Void
    ) {
        token = header.token
        concealed = header.concealed
        self.items = items
        self.link = link
        self.staging = staging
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
        _ = ask(OfferedRepresentation(item: item, representation: representation), ceiling: budget.limit) {
            completion($0?.bytes)
        }
    }

    /// Holds the pull of FILE or FOLDER representation `representation` of item `item`, its bytes charged to the
    /// offer's budget: `ended` hears the file or folder it landed at.
    func pullFile(
        item: Int, representation: Int, arrival: ItemArrival?, ended: @escaping @Sendable (URL?) -> Void
    ) -> any ClipboardPullHold {
        let key = OfferedRepresentation(item: item, representation: representation)
        guard let number = ask(key, ceiling: nil, arrival: arrival, { ended($0?.url) }) else { return Hold(nil) }
        return Hold { [self] cancelling in letGo(key, number, cancelling: cancelling) }
    }

    // MARK: Holds

    /// Holds `key`'s pull for an ask of at most `ceiling` bytes — nil for a FILE or FOLDER ask — that `ended`
    /// answers from what landed, or once the attempt that runs, or the next one, ends: the hold's number, nil when
    /// `key` names no representation, which `ended` answers nil.
    private func ask(
        _ key: OfferedRepresentation, ceiling: UInt64?, arrival: ItemArrival? = nil,
        _ ended: @escaping @Sendable (Content?) -> Void
    ) -> UInt64? {
        enum Next {
            case answer(Content?)
            case wait
            case start(Attempt, ItemArrival?)
        }
        guard items.indices.contains(key.item), items[key.item].representations.indices.contains(key.representation)
        else {
            ended(nil)
            return nil
        }
        let isInline = items[key.item].representations[key.representation].storage == .inline
        let waiter = Waiter(ceiling: isInline ? ceiling ?? 0 : nil, arrival: arrival, ended: ended)
        let (number, next) = state.withLock { state -> (UInt64, Next) in
            let number = state.number()
            var pull = state.pulls[key] ?? Pull()
            pull.holds += 1
            let next: Next
            switch pull.stage {
            case .landed(let landed):
                next = .answer(landed.admitted(by: waiter.ceiling) ? landed.content : nil)
            case .pulling:
                pull.waiting[number] = waiter
                next = .wait
            case .stopping, .removing, .idle:
                guard state.standing == .open else {
                    next = .answer(nil)
                    break
                }
                pull.waiting[number] = waiter
                guard case .idle = pull.stage else {
                    next = .wait
                    break
                }
                let (attempt, arrival) = begin(key, &pull, in: &state)
                next = .start(attempt, arrival)
            }
            state.pulls[key] = pull
            return (number, next)
        }
        switch next {
        case .answer(let content): ended(content)
        case .wait: break
        case .start(let attempt, let arrival): open(key, attempt, arrival: arrival)
        }
        return number
    }

    /// Begins the next attempt at `key`'s `pull` for the holds waiting on it, its unit on the offer's run of pulls:
    /// the attempt, and what the file it lands is handed to.
    private func begin(_ key: OfferedRepresentation, _ pull: inout Pull, in state: inout State)
        -> (attempt: Attempt, arrival: ItemArrival?)
    {
        began(key, in: &state)
        let waiting = pull.waiting.sorted { $0.key < $1.key }.map(\.value)
        let isInline = items[key.item].representations[key.representation].storage == .inline
        let attempt = Attempt(
            number: state.number(), ceiling: isInline ? waiting.compactMap(\.ceiling).max() : nil,
            account: budget.account())
        pull.stage = .pulling(attempt)
        return (attempt, waiting.lazy.compactMap(\.arrival).first)
    }

    /// Hold `number` on `key`'s pull lets go: once no hold waits on the attempt that runs, it stops, cancelled when
    /// `cancelling`; once no hold holds what one landed, that goes.
    private func letGo(_ key: OfferedRepresentation, _ number: UInt64, cancelling: Bool) {
        enum Then {
            case nothing
            case cancel(ItemPullID)
            case remove(Landed)
        }
        let then = state.withLock { state -> Then in
            guard var pull = state.pulls[key] else { return .nothing }
            defer { state.pulls[key] = pull }
            pull.holds -= 1
            pull.waiting[number] = nil
            switch pull.stage {
            case .pulling(let attempt) where pull.waiting.isEmpty:
                pull.stage = .stopping(attempt, cancelled: cancelling)
                guard cancelling, let id = attempt.id else { return .nothing }
                return .cancel(id)
            case .stopping(let attempt, cancelled: false) where cancelling && pull.waiting.isEmpty:
                pull.stage = .stopping(attempt, cancelled: true)
                return attempt.id.map(Then.cancel) ?? .nothing
            case .landed(let landed) where pull.holds == 0:
                pull.stage = .removing
                return .remove(landed)
            default:
                return .nothing
            }
        }
        switch then {
        case .nothing: break
        case .cancel(let id): link.cancelPull(id)
        case .remove(let landed): remove(landed, of: key)
        }
    }

    /// Removes what `landed` holds off the caller's thread — a folder of many files takes a while — then gives back
    /// its charge, and starts the next attempt at `key` for the holds that asked meanwhile, while the offer is open.
    private func remove(_ landed: Landed, of key: OfferedRepresentation) {
        DispatchQueue.global(qos: .utility).async { [self] in
            if let directory = landed.directory { ProcessStagingRoot.discard(directory) }
            landed.account.giveBack()
            let (failing, next) = state.withLock { state -> ([Waiter], (Attempt, ItemArrival?)?) in
                guard var pull = state.pulls[key], case .removing = pull.stage else { return ([], nil) }
                defer { state.pulls[key] = pull }
                pull.stage = .idle
                guard !pull.waiting.isEmpty, state.standing == .open else {
                    defer { pull.waiting = [:] }
                    return (Array(pull.waiting.values), nil)
                }
                return ([], begin(key, &pull, in: &state))
            }
            for waiter in failing { waiter.ended(nil) }
            if let (attempt, arrival) = next { open(key, attempt, arrival: arrival) }
        }
    }

    // MARK: Lifecycle

    /// A publication of the offer stands on this side's clipboard from now, until ``publicationEnded()``.
    func published() {
        state.withLock { $0.publications += 1 }
    }

    /// A publication of the offer stands no longer: nothing of it stays on this side's clipboard to ask for a
    /// representation or name a file one landed.
    func publicationEnded() {
        let landings = state.withLock { state in
            assert(state.publications > 0, "the end of a publication the offer does not count")
            state.publications -= 1
            return state.takeLandings()
        }
        for (key, landed) in landings { remove(landed, of: key) }
    }

    /// Ends the offer here: what landed stays servable while a publication of the offer stands, nothing more is
    /// pulled, every pull in flight is cancelled, and everyone waiting on one hears nil now. A run it cuts short — one
    /// with pulls in flight, or one a pull ended because the offer did — ends as `cut` says.
    func close(_ cut: ClipboardOfferCut) {
        close(cut, cancelling: true)
    }

    /// Ends the offer here as ``close(_:)`` says, cancelling the pulls in flight only when `cancelling`.
    private func close(_ cut: ClipboardOfferCut, cancelling: Bool) {
        let (stopped, ending) = state.withLock {
            state -> (Stopped, (ClipboardTransferOperation, ClipboardTransferOperation.Terminal)?) in
            let inFlight = state.pulls.values.contains { if case .pulling = $0.stage { true } else { false } }
            let cutShort = state.standing == .ending || inFlight
            let stopped = Self.cut(&state, cancelling: cancelling)
            guard cutShort, let readout = state.readout else {
                // A run still in its idle gap is let go of with the offer, which a standing publication outlives.
                state.readout = nil
                return (stopped, nil)
            }
            guard let terminal = cut.terminal(of: readout) else {
                // The readout retires unreported (`ClipboardTransferOperation`'s deinit).
                state.readout = nil
                return (stopped, nil)
            }
            return (stopped, (readout, terminal))
        }
        if let (readout, terminal) = ending { readout.finish(terminal) }
        stop(stopped)
    }

    /// What closing the offer stopped: the attempts it cancels, the holds waiting that hear nil, and the landings
    /// that go.
    private struct Stopped {
        var cancelled: [ItemPullID] = []
        var waiters: [Waiter] = []
        var landings: [(key: OfferedRepresentation, landed: Landed)] = []
    }

    /// Closes the offer in `state`: every attempt running stops, cancelled when `cancelling`, no hold waits on
    /// one any more, and what landed goes unless a publication of the offer stands.
    private static func cut(_ state: inout State, cancelling: Bool) -> Stopped {
        state.standing = .closed
        var stopped = Stopped()
        for (key, var pull) in state.pulls {
            stopped.waiters += pull.waiting.values
            pull.waiting = [:]
            switch pull.stage {
            case .pulling(let attempt), .stopping(let attempt, cancelled: false):
                pull.stage = .stopping(attempt, cancelled: cancelling)
                if cancelling, let id = attempt.id { stopped.cancelled.append(id) }
            case .stopping, .landed, .removing, .idle:
                break
            }
            state.pulls[key] = pull
        }
        stopped.landings = state.takeLandings()
        return stopped
    }

    /// Cancels the attempts `stopped` names, answers every hold it took nil, and removes the landings it took.
    private func stop(_ stopped: Stopped) {
        for id in stopped.cancelled { link.cancelPull(id) }
        for waiter in stopped.waiters { waiter.ended(nil) }
        for (key, landed) in stopped.landings { remove(landed, of: key) }
    }

    /// Tells the far side, over the connection the offer arrived on, that this side pulls nothing more of it, then
    /// ends the offer here as ``close(_:)`` does — but for its pulls in flight, which end as the offer does.
    func release(_ cut: ClipboardOfferCut) {
        link.releaseOffer(token)
        close(cut, cancelling: false)
    }

    /// The pull `id` of this offer landed further, as `landing` says.
    func advanced(_ id: ItemPullID, _ landing: ItemLandingProgress) {
        guard let (key, readout) = state.withLock({ state in state.opened[id].map { ($0.key, state.readout) } }),
            let readout
        else { return }
        readout.unitProgressed(id: key.unit, landed: landing.landed, declared: landing.declared)
    }

    /// The pull `id` of this offer ended with `result`. What it landed is kept while a hold holds it and the offer
    /// keeps anything.
    func ended(_ id: ItemPullID, _ result: ItemPullResult) {
        guard let opened = state.withLock({ $0.opened.removeValue(forKey: id) }) else { return }
        var landed: (content: Content, byteCount: UInt64?)?
        switch result {
        case .landed(.named(let name)):
            guard let directory = opened.directory else { break }
            let url = directory.appendingPathComponent(String(decoding: name, as: UTF8.self))
            if !opened.isInline {
                landed = (.staged(url), nil)
            } else if let size = Self.size(ofFile: name, in: directory) {
                landed = (.staged(url), size)
            }
        case .landed(.inline(let data)):
            if opened.directory == nil { landed = (.memory(data), UInt64(data.count)) }
        case .failed, .closed:
            break
        }
        guard let landed else {
            logger.log(
                .notice, "A clipboard pull ended without landing: \(String(describing: result), privacy: .public)")
            let error = result.error ?? WireError(.internal, debugDetail: "it landed nothing this side can serve")
            return settle(opened.key, opened.attempt, failedWith: error, directory: opened.directory)
        }
        self.landed()
        let (waiters, readout, idles, removing) = state.withLock {
            state -> ([Waiter], ClipboardTransferOperation?, Bool, Landed?) in
            guard var pull = state.pulls[opened.key], let attempt = pull.stage.attempt, attempt.number == opened.attempt
            else {
                assertionFailure("the end of an attempt its representation's pull does not hold")
                return ([], nil, false, nil)
            }
            defer { state.pulls[opened.key] = pull }
            let landing = Landed(
                content: landed.content, byteCount: landed.byteCount, account: attempt.account,
                directory: opened.directory)
            let waiters = Array(pull.waiting.values)
            pull.waiting = [:]
            // Every hold let go of an attempt that lands after all, or the offer keeps nothing: what it landed goes.
            let goes = pull.holds == 0 || !state.keepsLandings
            pull.stage = goes ? .removing : .landed(landing)
            return (waiters, state.readout, state.standing == .open, goes ? landing : nil)
        }
        readout?.unitEnded(id: opened.key.unit, succeeded: true)
        if idles { readout?.finishWhenIdle() }
        if let removing { remove(removing, of: opened.key) }
        for waiter in waiters {
            waiter.ended(Self.admits(landed.byteCount, by: waiter.ceiling) ? landed.content : nil)
        }
    }

    // MARK: Pulling

    /// Begins `key`'s unit on the offer's run of pulls, given readouts. A Cancel or the offer's end ends a run only
    /// in the step that closes the offer, and no pull starts on an offer that is not open.
    ///
    /// A run a file starts is floored at every file the offer has yet to land — each item's FILE or FOLDER
    /// representation, the one a paste of its file URL pulls; a run an INLINE representation starts, at nothing.
    private func began(_ key: OfferedRepresentation, in state: inout State) {
        guard let readouts else { return }
        let representation = items[key.item].representations[key.representation]
        let isFile = representation.isFileOrFolder
        let landed = Set(state.pulls.compactMap { key, pull in if case .landed = pull.stage { key } else { nil } })
        let items = items
        readouts.beginPull(
            unit: key.unit, expectedBytes: representation.sizeEstimate,
            name: isFile ? String(decoding: representation.name, as: UTF8.self) : nil, concealed: concealed,
            on: &state.readout, as: .paste, direction: .inbound,
            unlanded: { isFile ? items.unlandedFileEstimates(landed: landed.contains) : [] },
            onCancelRequested: { [weak self] in self?.cancel($0) ?? false })
    }

    /// A Cancel on `readout`, committed under the lock every pull starts under: while `readout` is the offer's run
    /// and still live, the run ends cancelled and the offer closes in that one step, so no pull starts in between.
    /// Then the pulls in flight are cancelled, and the exchange lets the offer go. Whether it cancelled.
    @MainActor
    private func cancel(_ readout: ClipboardTransferOperation) -> Bool {
        let stopped = state.withLock { state -> Stopped? in
            guard state.readout === readout, readout.endCancelledIfLive() else { return nil }
            return Self.cut(&state, cancelling: true)
        }
        guard let stopped else { return false }
        stop(stopped)
        cancelled(self)
        return true
    }

    /// Opens `attempt` at `key`, a FILE it lands handed to `arrival`, or settles it failed. A concealed offer's INLINE
    /// representation lands in memory: a password never reaches a disk.
    private func open(_ key: OfferedRepresentation, _ attempt: Attempt, arrival: ItemArrival?) {
        let representation = items[key.item].representations[key.representation]
        let isInline = representation.storage == .inline
        var directory: URL?
        let order: ItemPullOrder
        do {
            let landing: ItemLanding
            if isInline, concealed {
                landing = .memory
            } else {
                let reserved = try staging.reserveScratchDirectory()
                directory = reserved
                landing = .staged(
                    directory: reserved.path, name: .exactly(isInline ? Self.inlineName : representation.name))
            }
            // Every landing is charged, in memory or staged: the offer's INLINE representations hold no more
            // between them than the paste ceiling, nor its files beside them.
            let pulled = try link.order(
                token: token, item: UInt32(key.item), representation: UInt32(key.representation),
                byteCeiling: min(budget.remaining, attempt.ceiling ?? .max), landing: landing,
                account: attempt.account)
            order = representation.storage == .file ? arrival.map { pulled.handingOver(to: $0) } ?? pulled : pulled
        } catch {
            logger.log(.error, "Cannot land a clipboard pull: \(String(describing: error), privacy: .public)")
            let landingError = error as? WireError ?? WireError(.writeFailed, debugDetail: "its staging: \(error)")
            return settle(key, attempt.number, failedWith: landingError, directory: directory)
        }
        let opened = Opened(key: key, attempt: attempt.number, directory: directory, isInline: isInline)
        link.pullItem(order) { [self] result in
            switch result {
            case .success(let id):
                let cancelling = state.withLock { state -> Bool in
                    state.opened[id] = opened
                    guard var pull = state.pulls[key], var running = pull.stage.attempt,
                        running.number == attempt.number
                    else {
                        assertionFailure("an attempt opened that its representation's pull does not hold")
                        return true
                    }
                    defer { state.pulls[key] = pull }
                    running.id = id
                    switch pull.stage {
                    case .stopping(_, let cancelled):
                        pull.stage = .stopping(running, cancelled: cancelled)
                        return cancelled
                    default:
                        pull.stage = .pulling(running)
                        return false
                    }
                }
                registry.register(id, self)
                // Let go of, cancelling, before it opened.
                if cancelling { link.cancelPull(id) }
            case .failure(let error):
                logger.log(.notice, "A clipboard pull did not open: \(String(describing: error), privacy: .public)")
                settle(key, attempt.number, failedWith: error, directory: opened.directory)
            }
        }
    }

    /// Attempt `number` at `key`, landing in `directory`, landed nothing, failing with `error`: its charge returns and
    /// its directory goes — its sink is done with it, so that holds nothing — and the holds waiting on it hear nil. A TOO_LARGE INLINE attempt
    /// is made again, its unit starting over, for the asks that take more than it did; an attempt let go of is made
    /// again for the holds that asked since. One that ended only because the offer did leaves its run to the offer's
    /// end (``Standing/ending``); the run's readout records any other failure of an attempt a hold waited on, over the
    /// offer's budget for a TOO_LARGE one.
    private func settle(
        _ key: OfferedRepresentation, _ number: UInt64, failedWith error: WireError, directory: URL?
    ) {
        if let directory { ProcessStagingRoot.discard(directory) }
        let limit = budget.limit
        let (failing, next, idle) = state.withLock {
            state -> ([Waiter], (attempt: Attempt, arrival: ItemArrival?)?, ClipboardTransferOperation?) in
            guard var pull = state.pulls[key], let attempt = pull.stage.attempt, attempt.number == number else {
                assertionFailure("the end of an attempt its representation's pull does not hold")
                return ([], nil, nil)
            }
            defer { state.pulls[key] = pull }
            attempt.account.giveBack()
            let readout = state.readout
            readout?.unitEnded(id: key.unit, succeeded: false)
            let waited = if case .pulling = pull.stage { true } else { false }
            pull.stage = .idle
            if ClipboardOfferCut.endedWithOffer(error) {
                if state.standing == .open { state.standing = .ending }
                defer { pull.waiting = [:] }
                return (Array(pull.waiting.values), nil, nil)
            }
            var failing: [Waiter] = []
            var retrying = pull.waiting
            if waited {
                let refused = error.code == .tooLarge ? attempt.ceiling : nil
                retrying = pull.waiting.filter { waiter in refused.map { (waiter.value.ceiling ?? 0) > $0 } ?? false }
                failing = pull.waiting.values.filter { waiter in refused.map { (waiter.ceiling ?? 0) <= $0 } ?? true }
                if !failing.isEmpty {
                    readout?.recordShortfall(
                        ClipboardTransferFailure(pullEndedWith: error, fileCount: nil, limitBytes: limit))
                }
            }
            pull.waiting = retrying
            guard !retrying.isEmpty, state.standing == .open else {
                failing += retrying.values
                pull.waiting = [:]
                return (failing, nil, state.standing == .open ? readout : nil)
            }
            return (failing, begin(key, &pull, in: &state), nil)
        }
        for waiter in failing { waiter.ended(nil) }
        if let (attempt, arrival) = next {
            open(key, attempt, arrival: arrival)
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

/// A hold on a pull of a ``ClipboardRemoteOffer``, let go of once, through `letGo`, told whether it cancels; nil for
/// a hold on nothing.
private final class Hold: ClipboardPullHold {
    private let letGo: Locked<(@Sendable (_ cancelling: Bool) -> Void)?>

    init(_ letGo: (@Sendable (_ cancelling: Bool) -> Void)?) {
        self.letGo = Locked(letGo)
    }

    func cancel() { letGo(cancelling: true) }
    func release() { letGo(cancelling: false) }

    private func letGo(cancelling: Bool) {
        letGo.withLock { $0.take() }?(cancelling)
    }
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
