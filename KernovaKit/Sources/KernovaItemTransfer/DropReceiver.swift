// It lands through ItemSinkAdapter, which only Darwin and Linux have here.
#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaFileTree
import KernovaLogging
import KernovaSynchronization
import KernovaTransferProgress
import KernovaWire

/// A peer's DROP owner: it lands each offer the host drops into one directory, one item at a time in offer
/// order, each item's FILE or FOLDER representation under the offer's name for it, Keep Both-named against
/// what is already there. Once every item has landed but those the host could not serve, which it skips, it
/// releases the offer, so the host knows what landed from how its serves ended, and hands `landed` the names it
/// published.
///
/// A landing that fails, a landing directory this side cannot open, or an item with no FILE or FOLDER
/// representation stops the drop: it refuses the offer with that error, so the host hears why. An offer the host
/// withdraws lands nothing more, and hands `landed` nothing.
///
/// Each drop reports on one readout, each item's pull a unit of it. Every item of the offer is read before the
/// first pull, so the readout counts the whole drop from its first report: every item it will pull, and their
/// bytes when each has a size estimate. The readout begins once the first item's landing is ordered, which opens
/// the landing directory, so its clock leaves out the time the OS took asking the user. It ends with the drop:
/// completed at the release, failed at a refusal or when the host or the connection cuts the drop off. Its Cancel
/// refuses the offer `CANCELLED`, which ends the pull in flight `ITEM_OFFER_STALE`; what landed before stays.
///
/// Its work runs on its own serial queue, which opening the directory may block: the first landing in a
/// directory the OS guards waits there while the OS asks the user.
public final class DropReceiver<FileSystem: MutableTreeFileSystem>: Sendable {
    private struct Job: Sendable {
        var count: Int
        /// Every item of the offer, once read.
        var items: [OfferedItem] = []
        var next = 0
        var pull: ItemPullID?
        /// The name each landed item was published under, in offer order.
        var landed: [Data] = []
        var withdrawn = false
        /// The drop's readout, from the moment its first landing is ordered.
        var readout: ClipboardTransferOperation?

        /// The items it has yet to land, the one in flight among them.
        var unlanded: Int { count - next }
    }

    private let directory: String
    private let sink: ItemSinkAdapter<FileSystem>
    private let landed: @Sendable ([Data]) -> Void
    private let readouts: TransferReadouts
    private let logger: KernovaLogger
    private let queue = DispatchQueue(label: "app.kernova.drop-receiver", qos: .userInitiated)
    private let runtime = Locked<PeerAgentRuntime?>(nil)
    /// Every drop under way. A drop ends, under this lock, when its job leaves the table — its release, a
    /// refusal, its Cancel — or is marked withdrawn by the host's or the connection's end; a pull is asked for
    /// only under it, of a job that has not ended.
    private let jobs = Locked<[Data: Job]>([:])

    /// A receiver landing in the directory at the absolute path `directory` through `sink`, reporting each drop
    /// as `readouts` says, and handing each drop's published names, in offer order, to `landed`.
    public init(
        directory: String, sink: ItemSinkAdapter<FileSystem>, readouts: TransferReadouts, logger: KernovaLogger,
        landed: @escaping @Sendable ([Data]) -> Void
    ) {
        self.directory = directory
        self.sink = sink
        self.readouts = readouts
        self.logger = logger
        self.landed = landed
    }

    /// DROP's owner, for the router `runtime` is built with.
    public var owner: ItemFeatureOwner<Void> {
        ItemFeatureOwner(
            usable: { [self] usable in
                guard usable == nil else { return }
                queue.async { [self] in connectionEnded() }
            },
            events: { [self] _, event in
                // Handled where it arrives, so it reaches the readout ahead of its pull's end, which hops.
                if case .pullAdvanced(_, let id, let landing) = event { return advanced(id, landing) }
                queue.async { [self] in handle(event) }
            },
            content: { _, _, _ in
                .failure(WireError(.itemRepresentationUnavailable, debugDetail: "a peer offers no drops"))
            })
    }

    /// Pulls through `runtime`, the one built with ``owner``; before it starts.
    public func attach(_ runtime: PeerAgentRuntime) {
        self.runtime.withLock { $0 = runtime }
    }

    private func handle(_ event: ItemTransferEvent) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch event {
        case .offerReceived(let header):
            let token = header.token
            jobs.withLock { $0[token] = Job(count: header.count) }
            guard let runtime = runtime.withLock({ $0 }) else { return finish(token) }
            readOfferedItems(count: header.count, { runtime.readItem(token, item: $0, $1) }) { [self] items in
                queue.async { [self] in begin(token, items) }
            }
        case .offerEnded(_, .remote, let token, _):
            let idle = jobs.withLock { jobs -> Job? in
                jobs[token]?.withdrawn = true
                guard jobs[token]?.pull == nil else { return nil }
                return jobs.removeValue(forKey: token)
            }
            if let idle {
                logger.log(.notice, "The host withdrew a drop before it finished")
                interrupted(idle, of: token)
            }
        case .pullEnded(_, let id, let result):
            pullEnded(id, result)
        case .offerEnded(_, .local, _, _), .serveEnded, .offerRequested, .requestEnded, .pullAdvanced:
            break
        }
    }

    /// Every offer of the ended connection is gone with it; one whose pull is still committing ends with it.
    private func connectionEnded() {
        let idle = jobs.withLock { jobs -> [Data: Job] in
            for token in jobs.keys { jobs[token]?.withdrawn = true }
            defer { jobs = jobs.filter { $0.value.pull != nil } }
            return jobs.filter { $0.value.pull == nil }
        }
        for (token, job) in idle { interrupted(job, of: token) }
    }

    /// Starts landing the offer of `token` once every one of its `items` has been read, finishing it when one was
    /// not held.
    private func begin(_ token: Data, _ items: [OfferedItem]?) {
        guard let items else { return finish(token) }
        guard
            jobs.withLock({ jobs in
                guard jobs[token]?.withdrawn == false else { return false }
                jobs[token]?.items = items
                return true
            })
        else { return }
        advance(token)
    }

    /// Pulls the next item of the offer of `token`, or finishes the drop once there is none.
    private func advance(_ token: Data) {
        guard let job = jobs.withLock({ $0[token] }), !job.withdrawn else { return }
        guard job.next < job.count else { return finish(token) }
        pull(job.next, of: token)
    }

    /// The representation a drop lands of `item`, its first FILE or FOLDER one, with its index; nil when it has
    /// none.
    private static func carried(_ item: OfferedItem) -> (index: Int, representation: Representation)? {
        item.representations.firstIndex { [.file, .folder].contains($0.storage) }.map { ($0, item.representations[$0]) }
    }

    private func pull(_ index: Int, of token: Data) {
        guard let runtime = runtime.withLock({ $0 }), let job = jobs.withLock({ $0[token] }), !job.withdrawn else {
            return
        }
        guard let (representation, offered) = Self.carried(job.items[index]) else {
            let detail = "a dropped item offers no file or folder"
            logger.log(.error, "\(detail, privacy: .public)")
            return finish(token, refusing: WireError(.streamProtocolError, debugDetail: detail))
        }
        let order: ItemPullOrder
        do throws(WireError) {
            order = try sink.order(
                token: token, item: UInt32(index), representation: UInt32(representation), byteCeiling: .max,
                landing: .staged(directory: directory, name: .keepingBoth(offered.name)))
        } catch {
            logger.log(.error, "Cannot land a drop in \(directory, privacy: .private): \(error.code, privacy: .public)")
            return finish(token, refusing: error)
        }
        // The pull is asked for under the lock a Cancel commits under, so it is asked for before the Cancel's
        // refusal or not at all.
        let asked = jobs.withLock { jobs -> Bool in
            guard var job = jobs[token], !job.withdrawn else { return false }
            let readout = job.readout ?? makeReadout(for: job, of: token)
            job.readout = readout
            jobs[token] = job
            readout.unitBegan(
                id: UInt64(index), expectedBytes: offered.sizeEstimate,
                name: String(decoding: offered.name, as: UTF8.self))
            runtime.pullItem(order) { [self] result in
                switch result {
                case .success(let id):
                    self.jobs.withLock { $0[token]?.pull = id }
                case .failure(let error):
                    queue.async { [self] in
                        logger.log(.error, "A drop's pull did not open: \(error.code, privacy: .public)")
                        finish(token, refusing: error)
                    }
                }
            }
            return true
        }
        if !asked { logger.log(.notice, "A drop ended while its next item's landing was ordered") }
    }

    /// The readout of the drop of `token`, counting every item of `job` it will pull, and their bytes when each
    /// has an estimate; its clock starts now.
    private func makeReadout(for job: Job, of token: Data) -> ClipboardTransferOperation {
        let estimates = job.items.compactMap { Self.carried($0)?.representation.sizeEstimate }
        return ClipboardTransferOperation(
            gesture: .drop, direction: .inbound, peerName: readouts.peerName,
            expectedBytes: ClipboardTransferOperation.expectedBytes(estimates: estimates),
            expectedItems: estimates.count, revealDelay: readouts.revealDelay, clock: readouts.clock,
            onCancelRequested: { [weak self] in self?.cancel(token, $0) ?? false }, reporter: readouts.reporter)
    }

    /// The pull `id` landed further, as `landing` says.
    private func advanced(_ id: ItemPullID, _ landing: ItemLandingProgress) {
        guard let job = jobs.withLock({ $0.values.first { $0.pull == id } }), let readout = job.readout else { return }
        readout.unitProgressed(id: UInt64(job.next), landed: landing.landed, declared: landing.declared)
    }

    /// A Cancel on `readout`: while `readout` is the drop's and still live, it ends cancelled and the drop ends in
    /// that one step, so no later item's pull is asked for; then the offer is refused `CANCELLED`. Whether it
    /// cancelled.
    @MainActor
    private func cancel(_ token: Data, _ readout: ClipboardTransferOperation) -> Bool {
        let job = jobs.withLock { jobs -> Job? in
            guard jobs[token]?.readout === readout, readout.endCancelledIfLive() else { return nil }
            return jobs.removeValue(forKey: token)
        }
        guard let job else { return false }
        logger.log(.notice, "The user cancelled a drop")
        conclude(job, of: token, refusing: WireError(.cancelled, debugDetail: "the user cancelled the drop"))
        return true
    }

    private func pullEnded(_ id: ItemPullID, _ result: ItemPullResult) {
        guard
            let (token, job) = jobs.withLock({ jobs -> (Data, Job)? in
                guard let (token, job) = jobs.first(where: { $0.value.pull == id }) else { return nil }
                jobs[token]?.pull = nil
                if job.withdrawn { jobs[token] = nil }
                return (token, job)
            })
        else { return }
        let landedWhole = if case .landed = result { true } else { false }
        job.readout?.unitEnded(id: UInt64(job.next), succeeded: landedWhole)
        if job.withdrawn { return interrupted(job, of: token) }
        switch result {
        case .landed(.named(let name)):
            jobs.withLock { $0[token]?.landed.append(name) }
            next(token)
        case .closed(.resetByPeer(let error)) where Self.unservable.contains(error.code):
            logger.log(
                .warning,
                "The host could not serve a dropped item, \(error.code, privacy: .public) errno \(error.posixErrno, privacy: .public): it is skipped"
            )
            next(token)
        case .failed(let error), .closed(.resetByPeer(let error)), .closed(.resetLocally(let error)):
            logger.log(.error, "A dropped item did not land: \(error.code, privacy: .public)")
            finish(token, refusing: error)
        case .landed(.inline), .closed:
            logger.log(.error, "A dropped item did not land: \(String(describing: result), privacy: .public)")
            finish(token, refusing: WireError(.internal, debugDetail: "\(result)"))
        }
    }

    /// The codes a host resets a pull with when it cannot produce the item, which leaves the drop's other
    /// items to land.
    private static var unservable: Set<ErrorCode> { [.readFailed, .itemRepresentationUnavailable] }

    private func next(_ token: Data) {
        jobs.withLock { $0[token]?.next += 1 }
        advance(token)
    }

    /// Ends the drop of `token`: releases its offer, or refuses it with `error`.
    private func finish(_ token: Data, refusing error: WireError? = nil) {
        guard let job = jobs.withLock({ $0.removeValue(forKey: token) }) else { return }
        conclude(job, of: token, refusing: error)
    }

    /// Releases the offer of `token`, or refuses it with `error`, ending `job`'s readout with it, and hands on what
    /// landed of it.
    private func conclude(_ job: Job, of token: Data, refusing error: WireError?) {
        let runtime = runtime.withLock { $0 }
        if let error {
            // A refusal is owed an answer whether or not a landing began.
            (job.readout ?? makeReadout(for: job, of: token))
                .finish(.failed(ClipboardTransferFailure(pullEndedWith: error, fileCount: job.unlanded)))
            runtime?.refuseOffer(token, error)
        } else {
            job.readout?.finish(.completed)
            runtime?.releaseOffer(token)
        }
        logger.log(
            .notice,
            "A drop finished: \(job.landed.count, privacy: .public) of \(job.count, privacy: .public) items landed")
        if !job.landed.isEmpty { landed(job.landed) }
    }

    /// Ends `job`'s readout for the drop of `token` the host or the connection ended before it finished.
    private func interrupted(_ job: Job, of token: Data) {
        // A refusal is owed an answer whether or not a landing began.
        (job.readout ?? makeReadout(for: job, of: token)).finish(.failed(.interrupted(fileCount: job.unlanded)))
    }
}
#endif
