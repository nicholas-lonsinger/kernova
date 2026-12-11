#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaSynchronization
import KernovaTransferProgress
import KernovaWire

/// The serves of one offer of this side's and the readouts of their runs: each pull the far side makes of it — for a
/// paste there, or anything else there reading its clipboard, which this side cannot tell apart — is a unit of the
/// run under way, from its content asked for to its serve's end with the far side's verdict, its bytes those read
/// for sending. A run a file starts is floored at every file the far side has yet to land.
///
/// A run ends at its idle gap (``ClipboardTransferOperation/finishWhenIdle()``), at its Cancel, or once the offer has
/// ended and nothing it served is in flight; the next pull starts the next one, while the offer is open and this side
/// has not withdrawn it. A serve the far side cancelled — it cancels its pulls only as it lets the offer go — or one
/// that ended only because the offer did (``ClipboardOfferCut/endedWithOffer(_:)``) is unfinished, and the offer's end
/// decides how its run ends (``ClipboardOfferCut``): retired unreported when the far side released the offer; as this
/// side's withdrawal says when this side withdrew it first (``withdrawing(_:)``); failed `.interrupted` when anything
/// else ended it — the hub, the connection. Every other serve that landed nothing is read as every owner of a pull
/// reads it (``ClipboardTransferFailure/init(pullEndedWith:fileCount:limitBytes:)``) — a `TOO_LARGE` one over the paste
/// limit as the user set it, since the far side orders each pull at what is left of it — and a run that ends otherwise
/// complete fails with the latest such failure.
///
/// The readout's Cancel spends the offer: it ends the run and withdraws the offer here in one step, under the lock
/// every unit begins under, so no later pull begins a run; then `withdraw` withdraws it from the far side, so the far
/// side's pulls end and its clipboard stops holding it.
///
/// Safe from any thread: content is asked for on each pull's queue, and the rest arrives on the connection's.
final class ClipboardOfferServes: Sendable {
    private struct State {
        var ends = ServedPullEnds()
        /// The representations whose pull the far side landed.
        var landed: Set<OfferedRepresentation> = []
        /// The readout of the run under way, or of the last one; nil once a run the offer's end let go retired.
        var readout: ClipboardTransferOperation?
        /// Whether a serve of the run under way ended unfinished.
        var unfinished = false
        /// How this side's withdrawal leaves a run it cuts short, once this side withdrew the offer: no pull begins a
        /// run from then on.
        var withdrawal: ClipboardOfferCut?
        /// How the offer's end leaves a run it cut short, once the offer has ended.
        var offerEnd: ClipboardOfferCut?
    }

    private let items: [OfferedItem]
    private let concealed: Bool
    private let readouts: TransferReadouts
    private let pasteLimit: @Sendable () -> Int
    private let withdraw: @MainActor @Sendable () -> Void
    private let state = Locked(State())

    /// The serves of an offer of `items`, `concealed` or not, reported as `readouts` says, under the paste limit
    /// `pasteLimit` reads; `withdraw` withdraws the offer from the far side once a Cancel spends it.
    init(
        items: [OfferedItem], concealed: Bool, readouts: TransferReadouts, pasteLimit: @escaping @Sendable () -> Int,
        withdraw: @escaping @MainActor @Sendable () -> Void
    ) {
        self.items = items
        self.concealed = concealed
        self.readouts = readouts
        self.pasteLimit = pasteLimit
        self.withdraw = withdraw
    }

    /// Pull `id`'s content, of the representation `request` names, was asked for: its unit begins, unless its serve
    /// ended first, or the offer ended or was withdrawn.
    func contentAsked(_ id: ItemPullID, _ request: PullRequest) {
        let key = OfferedRepresentation(request)
        guard items.indices.contains(key.item), items[key.item].representations.indices.contains(key.representation)
        else { return }
        let representation = items[key.item].representations[key.representation]
        let isFile = representation.isFileOrFolder
        state.withLock { state in
            guard state.ends.contentAsked(id), state.offerEnd == nil, state.withdrawal == nil else { return }
            let landed = state.landed
            let previous = state.readout
            let readout = readouts.beginPull(
                unit: key.unit, expectedBytes: representation.sizeEstimate,
                name: representation.offeredName, concealed: concealed, on: &state.readout, as: .peerAsk,
                direction: .outbound,
                unlanded: { isFile ? items.unlandedFiles(landed: landed.contains) : [:] },
                onCancelRequested: { [weak self] in self?.cancel($0) ?? false })
            if readout !== previous { state.unfinished = false }
        }
    }

    /// The serve of the representation `request` names was read further for sending, as `progress` says: a
    /// FILE_OR_FOLDER's name and, for a file, its size are what its container's root declares.
    func advanced(_ request: PullRequest, _ progress: ItemServeProgress) {
        state.withLock(\.readout)?.unitProgressed(
            id: OfferedRepresentation(request).unit, landed: progress.read, declared: progress.declared,
            declaredWhole: progress.root?.declaresWhole ?? false, name: progress.root?.readoutName)
    }

    /// Pull `id`'s serve, of the representation `request` names, ended with the far side's verdict `result`: its
    /// unit ends. Whether nothing more reaches these serves: the offer has ended and nothing is in flight.
    func serveEnded(_ id: ItemPullID, _ request: PullRequest, _ result: ItemServeResult) -> Bool {
        let key = OfferedRepresentation(request)
        let limit = UInt64(clamping: pasteLimit())
        let (ending, done) = state.withLock { state -> (Ending?, Bool) in
            guard state.ends.serveEnded(id), let readout = state.readout else { return (nil, Self.isDone(state)) }
            switch result {
            case .landed:
                state.landed.insert(key)
            case .closed(.resetByPeer(let error)) where error.code == .cancelled:
                state.unfinished = true
            case .failed(let error), .closed(.resetByPeer(let error)), .closed(.resetLocally(let error)):
                if ClipboardOfferCut.endedWithOffer(error) {
                    state.unfinished = true
                } else {
                    readout.recordShortfall(
                        ClipboardTransferFailure(pullEndedWith: error, fileCount: nil, limitBytes: limit))
                }
            case .closed:
                readout.recordShortfall(.interrupted(fileCount: nil))
            }
            readout.unitEnded(id: key.unit, succeeded: result == .landed)
            guard state.offerEnd != nil else {
                readout.finishWhenIdle()
                return (nil, false)
            }
            return (Self.settle(&state), Self.isDone(state))
        }
        ending?.run()
        return done
    }

    /// This side withdraws the offer, leaving a run it cuts short as `cut` says, unless the far side released the
    /// offer first: no pull begins a run from now on. The first withdrawal is the one that counts.
    func withdrawing(_ cut: ClipboardOfferCut) {
        state.withLock { state in
            if state.withdrawal == nil { state.withdrawal = cut }
        }
    }

    /// The offer ended as `closure` says: no pull begins a run from now on, and the run under way ends once nothing it
    /// served is in flight. Whether nothing more reaches these serves.
    func offerEnded(_ closure: StreamClosure) -> Bool {
        let (ending, done) = state.withLock { state -> (Ending?, Bool) in
            if case .completed = closure {
                // The far side released it: it let go of what it had not landed.
                state.offerEnd = .retired
            } else {
                state.offerEnd = state.withdrawal ?? .interrupted
            }
            return (Self.settle(&state), Self.isDone(state))
        }
        ending?.run()
        return done
    }

    /// A run's terminal, run once the lock is released.
    private struct Ending {
        let readout: ClipboardTransferOperation
        let terminal: ClipboardTransferOperation.Terminal

        func run() { readout.finish(terminal) }
    }

    /// How the run under way ends, the offer having ended, once nothing it served is in flight: a run the offer's end
    /// retires goes unreported here.
    private static func settle(_ state: inout State) -> Ending? {
        guard let offerEnd = state.offerEnd, !state.ends.anyInFlight, let readout = state.readout else { return nil }
        guard state.unfinished else { return Ending(readout: readout, terminal: .completed) }
        guard let terminal = offerEnd.terminal(of: readout) else {
            // The readout retires unreported (`ClipboardTransferOperation`'s deinit).
            state.readout = nil
            return nil
        }
        return Ending(readout: readout, terminal: terminal)
    }

    private static func isDone(_ state: State) -> Bool {
        state.offerEnd != nil && !state.ends.anyInFlight
    }

    /// A Cancel on `readout`, committed under the lock every unit begins under: while `readout` is the run under way
    /// and still live, the run ends cancelled and this side withdraws the offer in that one step, so no pull begins a
    /// run in between, and nothing is left for the offer's end to report. Then the offer is withdrawn from the far
    /// side. Whether it cancelled.
    @MainActor
    private func cancel(_ readout: ClipboardTransferOperation) -> Bool {
        let cancelled = state.withLock { state -> Bool in
            guard state.readout === readout, readout.endCancelledIfLive() else { return false }
            if state.withdrawal == nil { state.withdrawal = .retired }
            return true
        }
        guard cancelled else { return false }
        withdraw()
        return true
    }
}

/// How an offer's end leaves a run of pulls of it that it cut short — this side's pulls of the far side's offer
/// (``ClipboardRemoteOffer``), or the far side's of this side's (``ClipboardOfferServes``).
enum ClipboardOfferCut: Sendable, Equatable {
    /// The run retires unreported.
    case retired
    /// The run fails with this.
    case failed(ClipboardTransferFailure)
    /// The run fails with this if its readout had been shown when it was cut short, and retires unreported if not:
    /// a run nobody saw has no transfer to report as cut short.
    case failedIfRevealed(ClipboardTransferFailure)

    /// How a run of `readout` this cut short ends: with its terminal, or nil when it retires unreported. Read
    /// where the cut is applied, so the readout's revealed state is the one at the moment the run ends.
    func terminal(of readout: ClipboardTransferOperation) -> ClipboardTransferOperation.Terminal? {
        switch self {
        case .retired: nil
        case .failed(let failure): .failed(failure)
        case .failedIfRevealed(let failure): readout.isRevealed ? .failed(failure) : nil
        }
    }

    /// The run fails, interrupted.
    static let interrupted = Self.failed(.interrupted(fileCount: nil))

    /// Whether a pull that ended with `error`, on either side of it, ended only because its offer did
    /// (`ITEM_OFFER_STALE`): its run is unfinished, and the offer's end, which says why, decides how the run ends,
    /// whichever of the two is heard first.
    static func endedWithOffer(_ error: WireError) -> Bool {
        error.code == .itemOfferStale
    }
}

/// One representation of one item of an offer.
struct OfferedRepresentation: Hashable, Sendable {
    var item: Int
    var representation: Int

    init(item: Int, representation: Int) {
        self.item = item
        self.representation = representation
    }

    /// The representation `request` pulls.
    init(_ request: PullRequest) {
        self.init(item: Int(request.item), representation: Int(request.representation))
    }

    /// The unit its pulls report as on a readout, every attempt at it the same one.
    var unit: UInt64 { UInt64(item) << 32 | UInt64(representation) }
}

extension Representation {
    /// Whether it is a FILE, FOLDER or FILE_OR_FOLDER: the one a paste of its item's file URL pulls.
    var isFileOrFolder: Bool { storage == .file || storage == .folder || storage == .fileOrFolder }

    /// The name a readout shows it by: the name the offer gives it, which a FILE or FOLDER has and an INLINE or
    /// FILE_OR_FOLDER has not.
    var offeredName: String? { name.isEmpty ? nil : String(decoding: name, as: UTF8.self) }
}

extension ItemRootDeclaration {
    /// The name a readout shows its item by: the one a FILE_OR_FOLDER's root carries; nil for every other root.
    var readoutName: String? { name.isEmpty ? nil : String(decoding: name, as: UTF8.self) }
}

extension [OfferedItem] {
    /// The unit of each item's FILE, FOLDER or FILE_OR_FOLDER representation that `landed` says has not landed, with
    /// its size estimate: what a run a file starts is floored at.
    func unlandedFiles(landed: (OfferedRepresentation) -> Bool) -> [UInt64: UInt64] {
        var files: [UInt64: UInt64] = [:]
        for index in indices {
            let representations = self[index].representations
            guard let file = representations.firstIndex(where: \.isFileOrFolder) else { continue }
            let key = OfferedRepresentation(item: index, representation: file)
            if !landed(key) { files[key.unit] = representations[file].sizeEstimate }
        }
        return files
    }
}

/// Which of each served pull's two ends has come and not the other: its content asked for, which begins its unit, and
/// its serve's end, which ends that unit. They come in either order, each once.
public struct ServedPullEnds: Sendable {
    private enum First: Sendable {
        case contentAsked
        case serveEnded
    }

    private var firsts: [ItemPullID: First] = [:]

    /// No pull's end has come.
    public init() {}

    /// Pull `id`'s content was asked for: whether its unit begins, which it does unless its serve ended first.
    public mutating func contentAsked(_ id: ItemPullID) -> Bool {
        guard firsts.removeValue(forKey: id) == nil else { return false }
        firsts[id] = .contentAsked
        return true
    }

    /// Pull `id`'s serve ended: whether its unit ends, which it does once its content was asked for; until then, the
    /// ask still to come begins nothing.
    public mutating func serveEnded(_ id: ItemPullID) -> Bool {
        guard firsts.removeValue(forKey: id) == .contentAsked else {
            firsts[id] = .serveEnded
            return false
        }
        return true
    }

    /// Whether a unit has begun whose serve has not ended.
    var anyInFlight: Bool { firsts.values.contains(.contentAsked) }
}
#endif
