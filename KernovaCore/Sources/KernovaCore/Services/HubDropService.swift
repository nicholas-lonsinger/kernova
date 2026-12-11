import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaLogging
import KernovaPasteboard
import KernovaStaging
import KernovaTransferProgress
import KernovaWire
import Synchronization

/// The host's DROP owner: it offers what is dropped on a VM's display to the hub, which opens it on DROP's
/// console peer, serves each pull of it, and shows each drop on the VM's transfer report as one readout, with
/// its Cancel, for whichever guest OS takes it.
///
/// A dropped file promise is called in as the drop is taken, so the offer carries an item per name its source
/// gives, and every pull of one waits for its file. The readout counts every item the offer carries from its
/// first report, and their bytes when each has a size estimate. Each item the peer pulls is a unit of it, from
/// its serve's start until its serve ends with the peer's verdict, its bytes those read for sending; until the
/// peer's first pull, the readout stands at none sent.
///
/// Each offer ends once, whichever end ends it, and its readout with it: the peer releasing it once every item
/// has landed but those this side could not serve, or refusing it with why it could not land one; the hub
/// withdrawing it when DROP's console peer changes; or the readout's Cancel, which withdraws it `CANCELLED` and
/// reports nothing more, the peer keeping what landed before. A released drop is accounted from this side's own
/// record: what the read left out, and each item whose serve this side ended for want of it, by the entry that
/// failed. Each such end comes before the release, which answers it. Nothing is offered again.
package final class HubDropService: Sendable {
    /// One open offer: what serves its pulls, where its promises land, what the drop carried, and its readout.
    private struct Offer {
        let source: ClipboardLocalOffer
        /// The files of the drop's promises, which `staging` holds.
        let promised: [CalledInFilePromise.File]
        let staging: URL?
        /// The drop's items that did not land, so far: those the read left out, after the offer's own, and each
        /// offered item this side could not serve.
        var tally: ItemTally
        /// The items the offer carries.
        let offered: Int
        /// The items the drop carried, offered or left out.
        let dropped: Int
        let readout: ClipboardTransferOperation
        /// The peer the hub opened the offer on, once it has.
        var peer: PeerHandle?
        /// Each pull of the offer one of whose two ends has come and not the other.
        var ends = ServedPullEnds()
    }

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "HubDropService")

    private let hub = Mutex<AgentHub?>(nil)
    private let stagingRoot: ProcessStagingRoot
    /// Every open offer. One leaves it once, as its drop ends: whichever of the hub's refusal, the offer's end
    /// and the readout's Cancel takes it first decides how the readout ends, and the others find it gone.
    private let offers = Mutex<[Data: Offer]>([:])
    /// Each pull's wait for its content, and the grant it is read under until its serve ends.
    private let serves = ClipboardServeWaits()
    private let reporter: ClipboardTransferReporter

    /// A service staging promises under `stagingRoot` and reporting to `reporter`.
    package init(stagingRoot: ProcessStagingRoot, reporter: ClipboardTransferReporter) {
        self.stagingRoot = stagingRoot
        self.reporter = reporter
    }

    /// DROP's owner, for the router `hub` is built with. A serve's progress and end, and the offer's end, reach
    /// the readout on the hub's queue, in the order the hub hands them on.
    package var owner: ItemFeatureOwner<PeerHandle> {
        ItemFeatureOwner(
            usable: { _ in },
            events: { [weak self] _, event in
                guard let self else { return }
                serves.end(by: event)
                switch event {
                case .serveAdvanced(_, _, let request, let progress):
                    advanced(request, progress)
                case .serveEnded(_, let id, let request, let result):
                    serveEnded(id, request, result)
                case .offerEnded(_, .local, let token, let closure):
                    ended(token, closure)
                default:
                    break
                }
            },
            content: { [weak self] id, request, representation in
                guard let self else {
                    return .failure(WireError(.itemOfferStale, debugDetail: "the drop is no longer offered"))
                }
                return content(id, request, representation)
            })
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
        var staging: URL?
        var promised: [CalledInFilePromise.File] = []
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
            promised = promises.flatMap(\.files)
        }
        Task { @MainActor [self, staging, promises, promised] in
            let (holding, lost) = await ClipboardPasteboardReader.readDrop(from: pasteboard, promises: promises)
            let outcome = ClipboardOfferComposer.drop(of: holding, vocabulary: PasteboardTypeVocabulary())
            guard case .offer(let source) = outcome else {
                release(staging, after: promised)
                guard case .nothingOfferable = outcome, !lost.isEmpty else {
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
            // The peer lands each item's one representation, its unit the item's index.
            let estimates = source.items.enumerated().map {
                (UInt64($0.offset), $0.element.representations.first?.sizeEstimate ?? 0)
            }
            let readout = ClipboardTransferOperation(
                gesture: .drop, direction: .outbound, peerName: peerName,
                expecting: Dictionary(uniqueKeysWithValues: estimates),
                onCancelRequested: { [weak self] in self?.cancel(token, $0) ?? false }, reporter: reporter)
            offers.withLock {
                $0[token] = Offer(
                    source: source, promised: promised, staging: staging,
                    tally: Self.tally(leavingOut: lost, after: source.items.count), offered: source.items.count,
                    dropped: source.items.count + lost.count, readout: readout)
            }
            hub.offerItems(ItemOffer(token: token, items: source.items), feature: .drop) { [self] result in
                switch result {
                case .success(let peer):
                    opened(token, on: peer)
                case .failure(let error):
                    refused(token, error)
                }
            }
        }
        return true
    }

    /// The hub opened the offer of `token` on `peer`, which a Cancel withdraws it from. One already cancelled is
    /// withdrawn now: nothing else removes an offer before its peer answers.
    private func opened(_ token: Data, on peer: PeerHandle) {
        let cancelled = offers.withLock { offers -> Bool in
            guard offers[token] != nil else { return true }
            offers[token]?.peer = peer
            return false
        }
        guard cancelled else { return }
        hub.withLock { $0 }?.withdrawOffer(token, code: .cancelled, from: peer)
    }

    /// The hub did not open the offer of `token`, for `error`.
    private func refused(_ token: Data, _ error: WireError) {
        guard let offer = offers.withLock({ $0.removeValue(forKey: token) }) else { return }
        Self.logger.log(.warning, "A drop was not offered: \(error.code, privacy: .public)")
        release(offer.staging, after: offer.promised)
        offer.readout.finish(.failed(Self.stop(error).map { .dropStopped($0) } ?? .sendFailed))
    }

    /// A Cancel on `readout`: while it is the readout of the open offer of `token` and still live, it ends
    /// cancelled and the offer leaves the table in that one step, so no later serve reaches either; then the
    /// offer is withdrawn `CANCELLED` from its peer, once the hub has opened it. Whether it cancelled.
    @MainActor
    private func cancel(_ token: Data, _ readout: ClipboardTransferOperation) -> Bool {
        let cancelled = offers.withLock { offers -> Offer? in
            guard offers[token]?.readout === readout, readout.endCancelledIfLive() else { return nil }
            return offers.removeValue(forKey: token)
        }
        guard let offer = cancelled else { return false }
        Self.logger.log(.notice, "The user cancelled a drop")
        release(offer.staging, after: offer.promised)
        if let peer = offer.peer { hub.withLock { $0 }?.withdrawOffer(token, code: .cancelled, from: peer) }
        return true
    }

    /// The serve of the item `request` names read further for sending, as `progress` says.
    private func advanced(_ request: PullRequest, _ progress: ItemServeProgress) {
        offers.withLock { $0[request.token]?.readout }?
            .unitProgressed(id: UInt64(request.item), landed: progress.read, declared: progress.declared)
    }

    /// The serve of pull `id`, of the item `request` names, ended with the peer's verdict `result`: its unit ends,
    /// and an item the peer skips because this side could not serve it is recorded so.
    private func serveEnded(_ id: ItemPullID, _ request: PullRequest, _ result: ItemServeResult) {
        offers.withLock { offers in
            guard var offer = offers[request.token] else { return }
            if case .closed(.resetLocally(let error)) = result, DropSkippedItem.resetCodes.contains(error.code) {
                // The peer skips the item; the shared reading of the error is how the notice words it.
                let failure: ItemPullFailure =
                    if case .itemFailed(let own) = ClipboardTransferFailure(pullEndedWith: error, fileCount: nil) {
                        own
                    } else {
                        .failed
                    }
                offer.tally.record(.failed(failure, folder: nil, promised: false), at: Int(request.item))
            }
            if offer.ends.serveEnded(id) {
                offer.readout.unitEnded(id: UInt64(request.item), succeeded: result == .landed)
            }
            offers[request.token] = offer
        }
    }

    /// Reports how the offer of `token` ended, by `closure`, unless a Cancel ended it first.
    private func ended(_ token: Data, _ closure: StreamClosure) {
        guard let offer = offers.withLock({ $0.removeValue(forKey: token) }) else { return }
        release(offer.staging, after: offer.promised)
        let items = offer.offered
        let failure: ClipboardTransferFailure
        switch closure {
        case .completed:
            var tally = offer.tally
            for item in 0..<items where !tally.hasEnded(item) { tally.record(.landed(folder: nil), at: item) }
            let account = tally.account(items: offer.dropped)
            guard tally.hasFailures else {
                Self.logger.log(.notice, "A drop landed all \(items, privacy: .public) item(s)")
                offer.readout.finish(.completed)
                return
            }
            Self.logger.log(
                .notice,
                "A drop landed \(account.landed, privacy: .public) of \(account.items, privacy: .public) item(s): \(String(describing: account), privacy: .public)"
            )
            offer.readout.finish(.failed(.shortfall(account)))
            return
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
        offer.readout.finish(.failed(failure))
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

    /// Why DROP was not usable, when `error` says it was not. A write that failed `ENOENT` naming no entry is the
    /// guest's open of the folder it lands drops in.
    static func stop(_ error: WireError) -> ClipboardDropStop? {
        switch error.code {
        case .disabledByPolicy: .turnedOff
        case .featureUnavailable where error.absence == .disabledByPolicy: .turnedOff
        case .featureUnavailable, .capabilityWithdrawn: .noAgent
        case .writeFailed where error.posixErrno == ENOENT && error.item == nil: .noDropFolder
        default: nil
        }
    }

    /// What a pull of `representation` of an open offer is served from, on the pull's own queue: a promise waits
    /// there for its source to write it, or for the pull to end. The pull's unit begins here, unless its serve has
    /// already ended.
    private func content(
        _ id: ItemPullID, _ request: PullRequest, _ representation: Representation
    ) -> Result<ItemContent, WireError> {
        offers.withLock { offers in
            guard var offer = offers[request.token] else { return }
            if offer.ends.contentAsked(id) {
                offer.readout.unitBegan(
                    id: UInt64(request.item), expectedBytes: representation.sizeEstimate,
                    name: String(decoding: representation.name, as: UTF8.self))
            }
            offers[request.token] = offer
        }
        let name = representation.name
        return serves.content(id, token: request.token) { [self] in await serve(request, named: name) }
    }

    /// The answer to `request`, of the representation named `name`: a `READ_FAILED` names it as its entry.
    @MainActor
    private func serve(_ request: PullRequest, named name: Data) async -> ClipboardServeWaits.Answer {
        guard let source = offers.withLock({ $0[request.token]?.source }) else {
            return .init(.failure(WireError(.itemOfferStale, debugDetail: "the drop is no longer offered")))
        }
        let served: ClipboardServed
        do throws(ClipboardServeError) {
            served = try await source.serve(
                item: Int(request.item), representation: Int(request.representation), byteCeiling: request.byteCeiling)
        } catch {
            switch error {
            case .movedOn:
                assertionFailure("a drop's holding serves no pasteboard type, so nothing moves on from it")
                return .init(.failure(WireError(.itemOfferStale, debugDetail: "the drop moved on")))
            case .unavailable:
                return .init(
                    .failure(WireError(.itemRepresentationUnavailable, debugDetail: "the dropped item is gone")))
            case .readFailed:
                return .init(
                    .failure(
                        WireError(
                            .readFailed, item: ItemFailureValue(path: [name]),
                            debugDetail: "the dropped item could not be read")))
            case .tooLarge(let limitBytes):
                return .init(
                    .failure(
                        WireError(.tooLarge, limit: limitBytes, debugDetail: "the dropped item holds more than it")))
            }
        }
        switch served.representation {
        case .file(let url), .folder(let url):
            return .init(.success(.tree(path: url.path)), access: served.access)
        case .item(let url, let name):
            return .init(.success(.item(path: url.path, name: name)), access: served.access)
        case .bytes(let data):
            return .init(.success(.inline(data)))
        }
    }

    #if DEBUG
    /// How many offers are open; tests only.
    var openOffersForTesting: Int { offers.withLock(\.count) }
    #endif

    /// Reports `failure` of a drop onto the VM `peerName` names that opened no offer, so has no readout: as a
    /// gesture of its own.
    @MainActor
    private func report(_ failure: ClipboardTransferFailure, to peerName: String) {
        reporter.gestureBegan()
        reporter.refuse(ClipboardTransferRefusal(gesture: .drop, failure: failure, peerName: peerName))
    }

    /// Removes a drop's promise staging once each of `files`, its promises' files, has landed or failed.
    private func release(_ staging: URL?, after files: [CalledInFilePromise.File]) {
        guard let staging else { return }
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
