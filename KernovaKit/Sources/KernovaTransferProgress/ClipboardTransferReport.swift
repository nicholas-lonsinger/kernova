#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// The user action a transfer serves, from the reporting side's point of view.
public enum ClipboardTransferGesture: Equatable, Sendable {
    /// This side's user pasted the peer's offer — a pasteboard promise firing and
    /// pulling the bytes it advertised. The app pasted into sits blocked until
    /// the bytes land.
    case paste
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

    /// Whether someone is waiting in front of a screen for this gesture to end,
    /// which is what earns its readout the callout that shows by itself.
    ///
    /// A paste holds the app it is pasting into; a drop or a drag out leaves
    /// the files missing where the user put them until it lands. The rest run
    /// behind whatever the user is doing.
    public var isAwaited: Bool { self == .paste || self == .drop || self == .dragOut }

    /// Where its readout falls among concurrent ones, higher first
    /// (``ClipboardTransferReport/readsBefore(_:_:)``).
    ///
    /// The order ``isAwaited`` implies, with the paste that holds an app ahead
    /// of the drop or drag whose files have not landed yet: a drop started
    /// mid-paste never takes the bar off the transfer someone is sitting in
    /// front of.
    public var readoutRank: Int {
        switch self {
        case .paste: 2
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
    /// Something on the receiving side asked its clipboard for the copy, and the clipboard did not take the bytes, so
    /// the asker got nothing: over `limitBytes`, the most it takes, when that is why; nil when the receiving side does
    /// not know why.
    case askRefused(limitBytes: Int?)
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
    public var deliveredTheRest: Bool {
        switch self {
        case .itemsSkipped, .filesLeftOut: true
        case .shortfall(let account): account.landed > 0
        default: false
        }
    }
}

/// How a clipboard operation ended.
public enum ClipboardTransferOutcome: Equatable, Sendable {
    /// Ran to its end; `final` is the last readout, so a surface can dwell on the
    /// bar at 100 %.
    case completed(final: ClipboardProgressSnapshot)
    /// Stopped by the user; `final` is where the bar stopped, below 100 % by
    /// design.
    case cancelled(final: ClipboardProgressSnapshot)
    /// Did not deliver what the gesture asked for.
    case failed(ClipboardTransferFailure)
}

/// One finished clipboard operation, with everything a surface needs to write
/// the sentence for it.
public struct ClipboardTransferFinish: Equatable, Sendable {
    /// The user action the operation served.
    public let gesture: ClipboardTransferGesture
    /// How it ended.
    public let outcome: ClipboardTransferOutcome
    /// Display name of the machine on the other end.
    public let peerName: String
    /// Re-fire identity: two finishes of the same kind from separate events
    /// compare unequal, so a surface can re-show a message it already dismissed.
    public let date: Date

    /// Records one operation's terminal.
    public init(
        gesture: ClipboardTransferGesture, outcome: ClipboardTransferOutcome, peerName: String,
        date: Date = Date()
    ) {
        self.gesture = gesture
        self.outcome = outcome
        self.peerName = peerName
        self.date = date
    }

    /// The failure this finish carries, or `nil` when it did not fail.
    public var failure: ClipboardTransferFailure? {
        guard case .failed(let failure) = outcome else { return nil }
        return failure
    }

    /// The last readout of an operation that ran, or `nil` for one that failed
    /// without one.
    public var finalSnapshot: ClipboardProgressSnapshot? {
        switch outcome {
        case .completed(let final), .cancelled(let final): return final
        case .failed: return nil
        }
    }

    /// What the log records of a finish that did not deliver everything, partial or failed; nil for one that
    /// did.
    var logLine: String? {
        guard let failure else { return nil }
        let ending = failure.deliveredTheRest ? "was partial" : "failed"
        return "\(gesture) with '\(peerName)' \(ending): \(failure)"
    }

    /// Whether two finishes describe the same news, ignoring when it happened.
    ///
    /// The N pasteboard fires of one refused multi-file paste each report the
    /// same refusal; this is what lets them collapse into one.
    public func isSameNews(as other: ClipboardTransferFinish) -> Bool {
        gesture == other.gesture && outcome == other.outcome && peerName == other.peerName
    }
}

/// One side's clipboard transfer state for one peer — the single value every
/// progress and refusal surface renders: a list every entry of it, a surface
/// with room for one readout ``shown``.
public struct ClipboardTransferReport: Equatable, Sendable {
    /// Every operation past its reveal gate, in readout order
    /// (``readsBefore(_:_:)``).
    public let running: [ClipboardProgressSnapshot]
    /// The last operation to end, while it stands: one that completed or was
    /// cancelled for the reporter's dwell, one that failed until something
    /// answers it.
    public let finished: ClipboardTransferFinish?

    /// A report of `running`, put in readout order, and `finished`.
    public init(running: [ClipboardProgressSnapshot], finished: ClipboardTransferFinish?) {
        self.running = running.sorted(by: Self.readsBefore)
        self.finished = finished
    }

    /// Nothing to show.
    public static let idle = ClipboardTransferReport(running: [], finished: nil)

    /// The refusal that stands, or `nil` when ``finished`` did not fail.
    public var refusal: ClipboardTransferFinish? {
        finished?.failure == nil ? nil : finished
    }

    /// The readout a surface with room for one shows: the first running, else
    /// the last readout of one that completed or was cancelled. A refusal has
    /// no readout.
    public var shown: ClipboardProgressSnapshot? {
        running.first ?? finished?.finalSnapshot
    }

    /// How many running operations a surface showing only ``shown`` leaves out.
    public var pendingBehind: Int { max(0, running.count - 1) }

    /// Whether `lhs` reads before `rhs`: the higher
    /// ``ClipboardTransferGesture/readoutRank``, then the one begun later —
    /// across peers too, since operation identities are minted in one order.
    public static func readsBefore(_ lhs: ClipboardProgressSnapshot, _ rhs: ClipboardProgressSnapshot) -> Bool {
        (lhs.gesture.readoutRank, lhs.operationID) > (rhs.gesture.readoutRank, rhs.operationID)
    }
}
