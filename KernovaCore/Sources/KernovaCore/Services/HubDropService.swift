import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaKit
import KernovaLogging
import KernovaTransferProgress
import KernovaWire
import Synchronization

/// The host's DROP owner: it offers what is dropped on a VM's display to the hub, which opens it on DROP's
/// console peer, serves each pull of it, and reports on the VM's transfer report how each drop ended.
///
/// A dropped file promise is called in as the drop is taken, so the offer carries an item per name its source
/// gives, and every pull of one waits for its file. Each offer ends once, whichever end ends it: the peer
/// releasing it once every item has landed but those this side could not serve, or refusing it with why it could
/// not land one — `CANCELLED` when the guest's user stopped it, which reports nothing — or the hub withdrawing it
/// when DROP's console peer changes. A released drop is accounted from this side's own record: what the read left
/// out, and each item whose serve this side ended for want of it, by the entry that failed. Each such end comes
/// before the release, which answers it. Nothing is offered again.
package final class HubDropService: Sendable {
    /// One open offer: what serves its pulls, where its promises land, and what the drop carried.
    private struct Offer {
        let source: ClipboardOfferSource
        let peerName: String
        let promises: [CalledInFilePromise]
        let staging: URL?
        /// The drop's items that did not land, so far: those the read left out, after the offer's own, and each
        /// offered item this side could not serve.
        var tally: ItemTally
        /// The items the drop carried, offered or left out.
        let dropped: Int
        /// When the drop was taken.
        let began: Date
    }

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "HubDropService")

    private let hub = Mutex<AgentHub?>(nil)
    private let stagingRoot: ProcessStagingRoot
    /// Read and written on the main actor only; a lock because the service is shared with the hub's queue.
    private let offers = Mutex<[Data: Offer]>([:])
    /// Each pull's wait for its content, and the grant it is read under until its serve ends.
    private let serves = ClipboardServeWaits()
    private let reporter: ClipboardTransferReporter

    /// A service staging promises under `stagingRoot` and reporting to `reporter`.
    package init(stagingRoot: ProcessStagingRoot, reporter: ClipboardTransferReporter) {
        self.stagingRoot = stagingRoot
        self.reporter = reporter
    }

    /// DROP's owner, for the router `hub` is built with.
    package var owner: ItemFeatureOwner<PeerHandle> {
        ItemFeatureOwner(
            usable: { _ in },
            events: { [self] _, event in
                serves.end(by: event)
                DispatchQueue.main.async { [self] in MainActor.assumeIsolated { handle(event) } }
            },
            content: { [self] id, request, representation in content(id, request, representation) })
    }

    /// Offers through `hub`, the one built with ``owner``.
    package func attach(_ hub: AgentHub) {
        self.hub.withLock { $0 = hub }
    }

    /// Takes a drop of `pasteboard` onto the display of the VM `peerName` names, whose promises `promises`
    /// are, as `NSPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self])` returns them: each is called
    /// in now, and the drop is offered once its items are read. Whether it was taken: a drop taken that offers
    /// nothing is reported instead.
    @MainActor
    package func drop(
        _ pasteboard: any ClipboardReadPasteboard, promises receivers: [any FilePromiseReceiving], peerName: String
    ) -> Bool {
        guard let hub = hub.withLock({ $0 }) else { return false }
        let began = Date()
        reporter.gestureBegan()
        var staging: URL?
        var promises: [CalledInFilePromise] = []
        if !receivers.isEmpty {
            let directory = stagingRoot.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try stagingRoot.createDirectory(at: directory)
            } catch {
                Self.logger.log(
                    .error, "Cannot stage a dropped file promise: \(error.localizedDescription, privacy: .public)")
                report(.itemsUnreadable, to: peerName)
                return true
            }
            staging = directory
            let queue = OperationQueue()
            promises = receivers.map { CalledInFilePromise.callIn($0, into: directory, operationQueue: queue) }
        }
        Task { @MainActor [self, staging, promises] in
            let outcome = await ClipboardPasteboardReader.readDropOffer(from: pasteboard, promises: promises)
            guard case .offer(let source, let lost) = outcome else {
                release(staging, after: promises)
                guard case .nothingOfferable(let lost) = outcome, !lost.isEmpty else {
                    return report(.itemsUnreadable, to: peerName)
                }
                let account = Self.tally(leavingOut: lost, after: 0).account(items: lost.count)
                return report(.shortfall(account), to: peerName)
            }
            if !lost.isEmpty {
                Self.logger.log(
                    .warning,
                    "\(lost.count, privacy: .public) dropped item(s) were left out: gone, or not openable by this process"
                )
            }
            let token = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            offers.withLock {
                $0[token] = Offer(
                    source: source, peerName: peerName, promises: promises, staging: staging,
                    tally: Self.tally(leavingOut: lost, after: source.items.count),
                    dropped: source.items.count + lost.count, began: began)
            }
            hub.offerItems(ItemOffer(token: token, items: source.items), feature: .drop) { [self] result in
                guard case .failure(let error) = result else { return }
                DispatchQueue.main.async { [self] in
                    MainActor.assumeIsolated { refused(token, error) }
                }
            }
        }
        return true
    }

    /// The hub did not open the offer of `token`, for `error`.
    @MainActor
    private func refused(_ token: Data, _ error: WireError) {
        guard let offer = offers.withLock({ $0.removeValue(forKey: token) }) else { return }
        Self.logger.log(.warning, "A drop was not offered: \(error.code, privacy: .public)")
        release(offer.staging, after: offer.promises)
        report(Self.stop(error).map { .dropStopped($0) } ?? .sendFailed, to: offer.peerName)
    }

    @MainActor
    private func handle(_ event: ItemTransferEvent) {
        switch event {
        case .serveEnded(_, _, let request, .closed(.resetLocally(let error)))
        where DropSkippedItem.resetCodes.contains(error.code):
            // The peer skips the item; the shared reading of the error is how the notice words it.
            let failure: ItemPullFailure =
                if case .itemFailed(let own) = ClipboardTransferFailure(pullEndedWith: error, fileCount: nil) {
                    own
                } else {
                    .failed
                }
            offers.withLock {
                $0[request.token]?.tally.record(.failed(failure, folder: nil, promised: false), at: Int(request.item))
            }
        case .offerEnded(_, .local, let token, let closure):
            guard let offer = offers.withLock({ $0.removeValue(forKey: token) }) else { return }
            release(offer.staging, after: offer.promises)
            ended(offer, closure)
        default:
            break
        }
    }

    /// Reports how `offer` ended, by `closure`.
    @MainActor
    private func ended(_ offer: Offer, _ closure: StreamClosure) {
        let items = offer.source.items.count
        let failure: ClipboardTransferFailure
        switch closure {
        case .completed:
            var tally = offer.tally
            for item in 0..<items where !tally.hasEnded(item) { tally.record(.landed(folder: nil), at: item) }
            let account = tally.account(items: offer.dropped)
            guard tally.hasFailures else {
                Self.logger.log(.notice, "A drop landed all \(items, privacy: .public) item(s)")
                return reporter.completed(.drop, startedAt: offer.began)
            }
            Self.logger.log(
                .notice,
                "A drop landed \(account.landed, privacy: .public) of \(account.items, privacy: .public) item(s): \(String(describing: account), privacy: .public)"
            )
            return report(.shortfall(account), to: offer.peerName)
        case .resetByPeer(let error) where error.code == .cancelled:
            return Self.logger.log(.notice, "The guest's user cancelled a drop")
        case .resetByPeer(let error):
            failure =
                Self.stop(error).map { .dropStopped($0) }
                ?? ClipboardTransferFailure(pullEndedWith: error, fileCount: items)
        case .resetLocally(let error):
            // CANCELLED is the hub moving DROP to another console peer; the registry's other CANCELLED reset,
            // of an offer ENDed before it is whole, follows nothing a DropReceiver sends.
            failure =
                Self.stop(error).map { .dropStopped($0) }
                ?? (error.code == .cancelled ? .dropStopped(.movedToAnotherAgent) : .transferFailed)
        case .connectionClosedLocally, .connectionClosedByPeer, .connectionLost:
            failure = .interrupted(fileCount: items)
        }
        Self.logger.log(.warning, "A drop ended before it landed: \(String(describing: closure), privacy: .public)")
        report(failure, to: offer.peerName)
    }

    /// A tally of a drop whose read left out the files `lost` names, recorded after its `offered` items.
    private static func tally(leavingOut lost: [String], after offered: Int) -> ItemTally {
        var tally = ItemTally()
        for (index, name) in lost.enumerated() {
            let unread = ItemTally.Outcome.failed(.unreadable(entry: ItemEntry([name])), folder: nil, promised: false)
            tally.record(unread, at: offered + index)
        }
        return tally
    }

    /// Why DROP was not usable, when `error` says it was not.
    static func stop(_ error: WireError) -> ClipboardDropStop? {
        switch error.code {
        case .disabledByPolicy: .turnedOff
        case .featureUnavailable where error.absence == .disabledByPolicy: .turnedOff
        case .featureUnavailable, .capabilityWithdrawn: .noAgent
        default: nil
        }
    }

    /// What a pull of `representation` of an open offer is served from, on the pull's own queue: a promise waits
    /// there for its source to write it, or for the pull to end.
    private func content(
        _ id: ItemPullID, _ request: PullRequest, _ representation: Representation
    ) -> Result<ItemContent, WireError> {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard let wait = serves.open(id, token: request.token) else {
            return .failure(WireError(.cancelled, debugDetail: "the pull ended before it was served"))
        }
        let serving = Task { @MainActor [self] in wait.answer(await serve(request, named: representation.name)) }
        let answer = wait.result()
        serving.cancel()
        serves.served(id, holding: answer.access)
        return answer.content
    }

    /// The answer to `request`, of the representation named `name`: a `READ_FAILED` names it as its entry.
    @MainActor
    private func serve(_ request: PullRequest, named name: Data) async -> ClipboardServeWaits.Answer {
        guard let source = offers.withLock({ $0[request.token]?.source }) else {
            return .init(.failure(WireError(.itemOfferStale, debugDetail: "the drop is no longer offered")))
        }
        let served: ClipboardServed
        do throws(ClipboardServeError) {
            served = try await source.serve(item: Int(request.item), representation: Int(request.representation))
        } catch {
            return .init(
                .failure(
                    error == .unavailable
                        ? WireError(.itemRepresentationUnavailable, debugDetail: "the dropped item is gone")
                        : WireError(
                            .readFailed, item: ItemFailureValue(path: [name]),
                            debugDetail: "the dropped item could not be read")))
        }
        switch served.representation {
        case .file(let url), .folder(let url):
            return .init(.success(.tree(path: url.path)), access: served.access)
        case .bytes(let data):
            return .init(.success(.inline(data)))
        }
    }

    #if DEBUG
    /// How many offers are open; tests only.
    var openOffersForTesting: Int { offers.withLock(\.count) }
    #endif

    @MainActor
    private func report(_ failure: ClipboardTransferFailure, to peerName: String) {
        reporter.finish(ClipboardTransferFinish(gesture: .drop, outcome: .failed(failure), peerName: peerName))
    }

    /// Removes a drop's promise staging once each file of each of its promises has landed or failed.
    @MainActor
    private func release(_ staging: URL?, after promises: [CalledInFilePromise]) {
        guard let staging else { return }
        let files = promises.flatMap(\.files)
        Task {
            for file in files { _ = try? await file.landed.value }
            do {
                try StagedItemRemoval.remove(at: staging)
            } catch {
                Self.logger.log(
                    .warning, "Cannot remove a drop's staged promises: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
