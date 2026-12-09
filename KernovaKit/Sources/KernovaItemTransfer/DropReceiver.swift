// It lands through ItemSinkAdapter, which only Darwin and Linux have here.
#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaLogging
import KernovaSynchronization
import KernovaWire

/// A session peer's DROP owner: it lands each offer the host drops into one folder, the one `folder` names as the
/// drop arrives, one item at a time in offer order, each item's FILE or FOLDER representation under the offer's
/// name for it, Keep Both-named against what is already there. Once every item has landed but those the host
/// could not serve, which it skips, it releases the offer, so the host knows what landed from how its serves
/// ended, and hands `landed` what it published. The host shows the drop's progress.
///
/// A landing that fails, a folder this side has none of or cannot open, or an item with no FILE or FOLDER
/// representation stops the drop: it refuses the offer with that error, so the host hears why, and hands `landed`
/// what it published before. An offer the host withdraws lands nothing more, and hands `landed` nothing.
///
/// Its work runs on its own serial queue, which opening the folder may block: the first landing in a folder the
/// OS guards waits there while the OS asks the user.
final class DropReceiver: Sendable {
    private struct Job: Sendable {
        var count: Int
        /// The folder the drop lands in, as `folder` named it when the drop arrived.
        let folder: String?
        /// Every item of the offer, once read.
        var items: [OfferedItem] = []
        var next = 0
        var pull: ItemPullID?
        /// The name each landed item was published under, in offer order.
        var landed: [Data] = []
        var withdrawn = false
    }

    private let folder: @Sendable () -> String?
    private let calls: PeerItemCalls
    private let landed: @Sendable (LandedDrop) -> Void
    private let logger: KernovaLogger
    private let queue = DispatchQueue(label: "app.kernova.drop-receiver", qos: .userInitiated)
    /// Every drop under way. A drop ends when its job leaves the table — its release or a refusal — or is marked
    /// withdrawn by the host's or the connection's end, each on `queue`; a pull's id is recorded from the
    /// runtime's queue, ahead of the pull's events.
    private let jobs = Locked<[Data: Job]>([:])

    /// A receiver landing through `calls` in the folder at the absolute path `folder` returns as each drop arrives,
    /// handing what each drop published to `landed`.
    init(
        folder: @escaping @Sendable () -> String?, calls: PeerItemCalls, logger: KernovaLogger,
        landed: @escaping @Sendable (LandedDrop) -> Void
    ) {
        self.folder = folder
        self.calls = calls
        self.logger = logger
        self.landed = landed
    }

    /// DROP's owner, for the router of the runtime `calls` reaches.
    var owner: ItemFeatureOwner<Void> {
        ItemFeatureOwner(
            usable: { [self] usable in
                guard usable == nil else { return }
                queue.async { [self] in connectionEnded() }
            },
            events: { [self] _, event in
                // Nothing here reads how far a pull has landed, so that needs no hop.
                if case .pullAdvanced = event { return }
                queue.async { [self] in handle(event) }
            },
            content: { _, _, _ in
                .failure(WireError(.itemRepresentationUnavailable, debugDetail: "a peer offers no drops"))
            })
    }

    private func handle(_ event: ItemTransferEvent) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch event {
        case .offerReceived(let header):
            let token = header.token
            let landing = folder()
            jobs.withLock { $0[token] = Job(count: header.count, folder: landing) }
            readOfferedItems(count: header.count, { [calls] in calls.readItem(token, item: $0, $1) }) {
                [self] items in
                queue.async { [self] in begin(token, items) }
            }
        case .offerEnded(_, .remote, let token, _):
            let idle = jobs.withLock { jobs -> Bool in
                jobs[token]?.withdrawn = true
                guard jobs[token]?.pull == nil else { return false }
                return jobs.removeValue(forKey: token) != nil
            }
            if idle { logger.log(.notice, "The host withdrew a drop before it finished") }
        case .pullEnded(_, let id, let result):
            pullEnded(id, result)
        case .offerEnded(_, .local, _, _), .serveAdvanced, .serveEnded, .offerRequested, .requestEnded,
            .clipboardRefused, .pullAdvanced:
            break
        }
    }

    /// Every offer of the ended connection is gone with it; one whose pull is still committing ends with it.
    private func connectionEnded() {
        jobs.withLock { jobs in
            for token in jobs.keys { jobs[token]?.withdrawn = true }
            jobs = jobs.filter { $0.value.pull != nil }
        }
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
        pull(job.next, of: job, token: token)
    }

    /// The representation a drop lands of `item`, its first FILE or FOLDER one, with its index; nil when it has
    /// none.
    private static func carried(_ item: OfferedItem) -> (index: Int, representation: Representation)? {
        item.representations.firstIndex { [.file, .folder].contains($0.storage) }.map { ($0, item.representations[$0]) }
    }

    private func pull(_ index: Int, of job: Job, token: Data) {
        guard let folder = job.folder else {
            let detail = "this side has no folder to land drops in"
            logger.log(.error, "\(detail, privacy: .public)")
            return finish(token, refusing: WireError(.writeFailed, posixErrno: ENOENT, debugDetail: detail))
        }
        guard let (representation, offered) = Self.carried(job.items[index]) else {
            let detail = "a dropped item offers no file or folder"
            logger.log(.error, "\(detail, privacy: .public)")
            return finish(token, refusing: WireError(.streamProtocolError, debugDetail: detail))
        }
        let order: ItemPullOrder
        do throws(WireError) {
            order = try calls.order(
                token: token, item: UInt32(index), representation: UInt32(representation), byteCeiling: .max,
                landing: .staged(directory: folder, name: .keepingBoth(offered.name)))
        } catch {
            logger.log(.error, "Cannot land a drop in \(folder, privacy: .private): \(error.code, privacy: .public)")
            return finish(token, refusing: error)
        }
        calls.pullItem(order) { [self] result in
            switch result {
            case .success(let id):
                jobs.withLock { $0[token]?.pull = id }
            case .failure(let error):
                queue.async { [self] in
                    logger.log(.error, "A drop's pull did not open: \(error.code, privacy: .public)")
                    finish(token, refusing: error)
                }
            }
        }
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
        if job.withdrawn { return }
        switch result {
        case .landed(.named(let name)):
            jobs.withLock { $0[token]?.landed.append(name) }
            next(token)
        case .closed(.resetByPeer(let error)) where DropSkippedItem.resetCodes.contains(error.code):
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

    private func next(_ token: Data) {
        jobs.withLock { $0[token]?.next += 1 }
        advance(token)
    }

    /// Ends the drop of `token`: releases its offer, or refuses it with `error`, and hands on what landed of it.
    private func finish(_ token: Data, refusing error: WireError? = nil) {
        guard let job = jobs.withLock({ $0.removeValue(forKey: token) }) else { return }
        if let error {
            calls.refuseOffer(token, error)
        } else {
            calls.releaseOffer(token)
        }
        logger.log(
            .notice,
            "A drop finished: \(job.landed.count, privacy: .public) of \(job.count, privacy: .public) items landed")
        if let folder = job.folder, !job.landed.isEmpty {
            landed(LandedDrop(folder: folder, names: job.landed.map { String(decoding: $0, as: UTF8.self) }))
        }
    }
}
#endif
