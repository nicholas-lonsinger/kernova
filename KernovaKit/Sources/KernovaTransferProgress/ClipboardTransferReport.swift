#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// The user action a transfer serves, from the reporting side's point of view.
public enum ClipboardTransferGesture: Equatable, Sendable {
    /// This side's user pasted the peer's offer — a pasteboard promise firing and
    /// pulling the bytes it advertised. The app pasted into sits blocked until
    /// the bytes land.
    case paste
    /// Something on the peer asked for this side's offer — a paste there, or
    /// another app reading its clipboard, which this side cannot tell apart —
    /// and this side sends what it asked for. Whatever asked waits for the
    /// bytes.
    case peerAsk
    /// The peer's clipboard written to this side's, whether passthrough or a
    /// Copy command brought it.
    case copy
    /// This side's clipboard offered to the peer, whether passthrough or a
    /// Copy command offered it.
    case forward
    /// Files dropped on the VM display — the host sends, the guest receives.
    case drop
    /// Files dragged out of the VM display onto the Mac — the guest sends, the
    /// host receives.
    case dragOut

    /// Whether something waits for this gesture to end, which is what earns its
    /// readout the callout that shows by itself.
    ///
    /// A paste holds the app it is pasting into, and an ask on the peer holds
    /// whatever asked; a drop or a drag out leaves the files missing where the
    /// user put them until it lands. The rest run behind whatever the user is
    /// doing.
    public var isAwaited: Bool {
        switch self {
        case .paste, .peerAsk, .drop, .dragOut: true
        case .copy, .forward: false
        }
    }

    /// Where its readout falls among concurrent ones, higher first
    /// (``ClipboardTransferReport/readsBefore(_:_:)``).
    ///
    /// The order ``isAwaited`` implies, with the ask that holds an app ahead
    /// of the drop or drag whose files have not landed yet: a drop started
    /// mid-paste never takes the bar off the transfer someone is sitting in
    /// front of.
    var readoutRank: Int {
        switch self {
        case .paste, .peerAsk: 2
        case .drop, .dragOut: 1
        case .copy, .forward: 0
        }
    }
}

/// Why a clipboard or drop transfer did not deliver what the gesture asked for.
///
/// One case per distinct sentence a surface must be able to write; the gesture it
/// is paired with supplies the rest of the wording.
public enum ClipboardTransferFailure: Equatable, Sendable {
    /// The volume the transfer lands on has no room. `needed` is the transfer
    /// size and `available` the free capacity, each `nil` when unknown.
    case diskFull(needed: UInt64?, available: Int64?)
    /// Over the transfer ceiling in force when the refusal was raised — the copy
    /// budget under `.copy`, this side's paste ceiling under `.paste`, the most a
    /// take lists of a drag's items under `.dragOut`.
    case tooLarge(limitBytes: Int)
    /// The session ended mid-transfer. `fileCount` is how many files a drop was
    /// still carrying; `nil` for a paste, which speaks of the clipboard.
    case interrupted(fileCount: Int?)
    /// The sending side withdrew its offer mid-transfer, before what was asked
    /// for had all crossed.
    case sourceChanged
    /// One side gave up waiting on the other — bytes that stopped arriving, or a
    /// peer that stopped taking the ones it had begun.
    case timedOut
    /// The transfer aborted for a reason with no more specific case.
    case transferFailed
    /// An item's pull failed for a reason of the item's own.
    case itemFailed(ItemPullFailure)
    /// Some of a drop's or a drag out's items did not land, each for a reason of its own, and the others did.
    case shortfall(ItemAccount)
    /// Items the sending side did not send whole, and the rest crossed whole;
    /// `count` is how many. A read of a pasteboard leaves out a file it cannot
    /// read or that is gone, the rest of its item crossing.
    case itemsSkipped(count: Int)
    /// None of the gesture's items could be read, so nothing was sent.
    case itemsUnreadable
    /// The drop offer itself could not be sent.
    case sendFailed
    /// This side ended a drop the VM had not finished landing, for the reason given.
    case dropStopped(ClipboardDropStop)
    /// The source's clipboard held nothing a copy could carry.
    case nothingToCopy
    /// A copy was written without its `count` files: with them, the copy is over the transfer ceiling `limitBytes`.
    case filesLeftOut(count: Int, limitBytes: Int)
    /// A copy's `count` files were left out, and the rest written or there was none: the receiving clipboard publishes
    /// no files, for `absence`.
    case filesNotPublished(count: Int, ClipboardFilesAbsence)
    /// Something on the receiving side asked its clipboard for the copy, and the clipboard did not take the bytes, so
    /// the asker got nothing.
    case askRefused
}

/// What a drop's or a drag out's items came to once some of them failed, all of it observed: how many items came to
/// each outcome and, when only one item failed for a reason that names an entry, the entry in it named.
///
/// A drag out's items land on this Mac. A drop's land in the VM, which ends the drop at the first one it can't
/// land, so its account counts only the items this Mac couldn't read or supply.
public struct ItemAccount: Equatable, Sendable {
    /// The items the gesture carried.
    public var items: Int
    /// The items written where they were dropped.
    public var landed = 0
    /// The items the landing side was not permitted (`EPERM`, `EACCES`) to write where they were dropped.
    public var refused = 0
    /// The items the serving side could not read.
    public var unreadable = FailedItems.none
    /// The items whose bytes arrived but could not be written on the landing side.
    public var unwritable = FailedItems.none
    /// The items the serving side never supplied.
    public var unsupplied = 0
    /// The items that failed for a reason with no more specific count.
    public var failed = 0
    /// Whether a refused item's folder took another item of the drag: the folder takes this side's writes, so the
    /// refusal was of the refused paths alone.
    public var refusedBesideLanded = false
    /// Whether a refused item was a promise, which its app in the VM writes only when called in, so no folder in
    /// the VM holds it.
    public var refusedPromise = false

    /// The account of `items` items, none of which has landed or failed yet.
    public init(items: Int) {
        self.items = items
    }
}

/// The items of a gesture that failed for one reason.
public enum FailedItems: Equatable, Sendable {
    /// None.
    case none
    /// One item, with the entry in it the failure named, when it named one.
    case one(entry: ItemEntry?)
    /// `count` items, two or more.
    case several(count: Int)
}

/// An entry of an offered item, by its path from that item: the item's own name, then each folder down to the
/// entry.
///
/// Its description withholds the names, which are the user's: a value interpolated into a public log line names
/// no file.
public struct ItemEntry: Equatable, Sendable, CustomStringConvertible {
    /// The path's components, the item's own name first; never empty.
    public let components: [String]

    /// The entry at `components`, or nil when there are none.
    public init?(_ components: [String]) {
        guard !components.isEmpty else { return nil }
        self.components = components
    }

    /// `<private>`, whatever the entry. A struct or an enum holding the entry prints this for it, since the entry
    /// has no debug description.
    public var description: String { "<private>" }
}

/// Why this side ended a drop the VM had not finished landing, as this side observed it.
public enum ClipboardDropStop: Equatable, Sendable {
    /// The VM's settings had file drops off.
    case turnedOff
    /// No guest agent in the VM was taking drops.
    case noAgent
    /// Another guest agent in the VM took the VM's drops over.
    case movedToAnotherAgent
    /// The VM had no folder to land the drop in.
    case noDropFolder
}

extension ClipboardTransferFailure {
    /// Whether the rest of what the gesture carried reached its destination and stays there: only this part is
    /// missing.
    var deliveredTheRest: Bool {
        switch self {
        case .itemsSkipped, .filesLeftOut, .filesNotPublished: true
        case .shortfall(let account): account.landed > 0
        default: false
        }
    }
}

/// A transfer that ended without failing — it completed, or the user cancelled it — with its last readout.
public struct ClipboardTransferEnd: Equatable, Sendable {
    /// How the transfer ended.
    public enum Ending: Equatable, Sendable {
        /// Ran to its end.
        case completed
        /// Stopped by the user.
        case cancelled
    }

    /// How the transfer ended.
    public let ending: Ending
    /// Its last readout: at 100 % for one that completed, where the bar stopped for one cancelled. An ended
    /// readout moves no more, so it has no speed and no time left.
    let final: ClipboardProgressSnapshot
    /// When it ended, which orders it among other ended transfers.
    let date: Date

    /// Records a transfer that ended as `ending`, its last readout `final`.
    init(ending: Ending, final: ClipboardProgressSnapshot, date: Date = Date()) {
        self.ending = ending
        self.final = final
        self.date = date
    }

    /// The transfer it ended, by the identity its readouts carried.
    var operationID: ClipboardTransferOperationID { final.operationID }
}

/// A transfer, or a gesture that never opened one, that did not deliver what the gesture asked for, with
/// everything a surface needs to write the sentence for it.
public struct ClipboardTransferRefusal: Equatable, Sendable {
    /// The user action the transfer served.
    public let gesture: ClipboardTransferGesture
    /// Why it did not deliver.
    public let failure: ClipboardTransferFailure
    /// Display name of the machine on the other end.
    let peerName: String
    /// Re-fire identity: two refusals of the same kind from separate events
    /// compare unequal, so a surface can re-show a message it already dismissed.
    public let date: Date

    /// Records one refusal.
    public init(
        gesture: ClipboardTransferGesture, failure: ClipboardTransferFailure, peerName: String,
        date: Date = Date()
    ) {
        self.gesture = gesture
        self.failure = failure
        self.peerName = peerName
        self.date = date
    }

    /// What the log records of the refusal, partial or failed.
    var logLine: String {
        let ending = failure.deliveredTheRest ? "was partial" : "failed"
        return "\(gesture) with '\(peerName)' \(ending): \(failure)"
    }

    /// Whether two refusals describe the same news, ignoring when it happened.
    ///
    /// The N pasteboard fires of one refused multi-file paste each report the
    /// same refusal; this is what lets them collapse into one.
    func isSameNews(as other: ClipboardTransferRefusal) -> Bool {
        gesture == other.gesture && failure == other.failure && peerName == other.peerName
    }
}

/// What a surface shows of one transfer: one running, or one that ended without failing.
public enum ClipboardTransferReadout: Equatable, Sendable {
    /// A transfer under way, at its latest readout.
    case running(ClipboardProgressSnapshot)
    /// A transfer that completed or was cancelled, for the reporter's dwell.
    case ended(ClipboardTransferEnd)

    /// The readout's progress values.
    public var snapshot: ClipboardProgressSnapshot {
        switch self {
        case .running(let snapshot): snapshot
        case .ended(let end): end.final
        }
    }
}

/// One side's clipboard transfer state for one peer — the single value every
/// progress and refusal surface renders: a list every entry of it, a surface
/// with room for one readout ``shown``.
public struct ClipboardTransferReport: Equatable, Sendable {
    /// Every operation past its reveal gate, in readout order
    /// (``readsBefore(_:_:)``).
    public let running: [ClipboardProgressSnapshot]
    /// Every operation that completed or was cancelled within the reporter's dwell, in the order they ended.
    public let ended: [ClipboardTransferEnd]
    /// The refusal that stands, until something answers, replaces or dismisses it.
    public let refusal: ClipboardTransferRefusal?

    /// A report of `running`, put in readout order, `ended`, put in end order, and `refusal`.
    public init(
        running: [ClipboardProgressSnapshot], ended: [ClipboardTransferEnd] = [],
        refusal: ClipboardTransferRefusal? = nil
    ) {
        self.running = running.sorted(by: Self.readsBefore)
        self.ended = ended.sorted { $0.date < $1.date }
        self.refusal = refusal
    }

    /// Nothing to show.
    public static let idle = ClipboardTransferReport(running: [])

    /// The readout a surface with room for one shows: the first running, else
    /// the last to end. A refusal has no readout.
    public var shown: ClipboardTransferReadout? {
        running.first.map(ClipboardTransferReadout.running) ?? ended.last.map(ClipboardTransferReadout.ended)
    }

    /// Every readout a list shows: running and ended transfers in one readout order
    /// (``readsBefore(_:_:)``), so a transfer that ends keeps its place among the rest.
    public var readouts: [ClipboardTransferReadout] {
        (running.map(ClipboardTransferReadout.running) + ended.map(ClipboardTransferReadout.ended))
            .sorted { Self.readsBefore($0.snapshot, $1.snapshot) }
    }

    /// The progress of every ``readouts`` entry as one value, for a surface that sums them up: their bytes
    /// moved over their bytes expected while every entry knows its bytes, otherwise the mean of their
    /// fractions; `0` with none.
    public var combinedFraction: Double {
        let snapshots = readouts.map(\.snapshot)
        guard !snapshots.isEmpty else { return 0 }
        if snapshots.allSatisfy(\.bytesKnown) {
            let total = snapshots.reduce(0.0) { $0 + Double($1.totalBytes) }
            guard total > 0 else { return 0 }
            return min(1, snapshots.reduce(0.0) { $0 + Double($1.bytesTransferred) } / total)
        }
        return snapshots.reduce(0) { $0 + $1.fractionComplete } / Double(snapshots.count)
    }

    /// How many running operations a surface showing only ``shown`` leaves out.
    public var pendingBehind: Int { max(0, running.count - 1) }

    /// Whether `lhs` reads before `rhs`: the higher
    /// ``ClipboardTransferGesture/readoutRank``, then the one begun later —
    /// across peers too, since operation identities are minted in one order.
    static func readsBefore(_ lhs: ClipboardProgressSnapshot, _ rhs: ClipboardProgressSnapshot) -> Bool {
        (lhs.gesture.readoutRank, lhs.operationID) > (rhs.gesture.readoutRank, rhs.operationID)
    }
}
