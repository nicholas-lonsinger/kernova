#if canImport(Darwin) || os(Linux)
import KernovaAgentCore
import KernovaLogging
import KernovaTransferProgress

/// When a side offers its clipboard to the other: the one thing the clipboard setting gates. Everything after an
/// offer is the same either way, and so is its end: a later copy on the side that offered withdraws it.
public enum ClipboardOfferGate: Sendable, Equatable {
    /// At each copy made while the ends are connected: passthrough.
    case everyCopy
    /// Only at a command: the host's "Copy to …" commands, which offer the Mac's clipboard and ask the guest to
    /// offer its own.
    case onCommand
}

/// Which end a ``ClipboardEnd`` is, the link a connection gives it, and what it reports on, fixed by its type.
public protocol ClipboardEndRole {
    /// The calls of the connection this end runs over.
    associatedtype Link: Sendable
    /// What this end reports on: the host's ``ClipboardEndReports``, which every readout and notice of a VM's
    /// clipboard is shown from, in both directions; nothing at a guest, whose transfers and refusals the Mac shows.
    associatedtype Reports
    /// The end its exchange is.
    static var side: ClipboardItemExchange.Side { get }
    /// `link`'s item calls, the ones every end makes.
    static func itemCalls(_ link: Link) -> any ClipboardItemLink
    /// Where the runs of this end's pulls, and of the far side's pulls of its offers, report: `reports`; nowhere
    /// when nil.
    static func runReports(_ reports: Reports) -> ClipboardEndReports?
    /// Raises what `event` carries where the Mac names it — the refusal this end's own clipboard raised, and what
    /// else the host reports of it — on `reports`, or by telling the host over `link`, the connection now, logging
    /// through `logger` what became of it.
    @MainActor
    static func raise(_ event: ClipboardEndEvent, over link: Link?, reports: Reports, logger: KernovaLogger)
}

/// The host's end, whose user's commands offer the Mac's clipboard and ask for the guest's.
public enum ClipboardHost: ClipboardEndRole {
    /// A link that can ask the guest for its clipboard.
    public typealias Link = any ClipboardHostItemLink
    /// The VM's reports.
    public typealias Reports = ClipboardEndReports
    /// ``ClipboardItemExchange/Side/host``.
    public static var side: ClipboardItemExchange.Side { .host }
    /// `link` itself.
    public static func itemCalls(_ link: any ClipboardHostItemLink) -> any ClipboardItemLink { link }
    /// `reports` itself.
    public static func runReports(_ reports: ClipboardEndReports) -> ClipboardEndReports? { reports }

    /// Reports on `reports` the refusal `event` carries, as raised here, and what else the host reports of it.
    @MainActor
    public static func raise(
        _ event: ClipboardEndEvent, over link: Link?, reports: ClipboardEndReports, logger: KernovaLogger
    ) {
        if let refusal = event.refusal { reports.record(refusal.reported(raisedBy: .host)) }
        if let report = event.hostReport { reports.record(report) }
    }
}

/// A guest agent's end, which has no command of its own and shows nothing of a transfer: it answers the host's
/// request for its clipboard, and tells the host each refusal it raises.
public enum ClipboardGuest: ClipboardEndRole {
    /// A link that can tell the host what this side's clipboard did not do.
    public typealias Link = any ClipboardGuestItemLink
    /// Nothing: the Mac shows this end's transfers and refusals.
    public typealias Reports = Void
    /// ``ClipboardItemExchange/Side/guest``.
    public static var side: ClipboardItemExchange.Side { .guest }
    /// `link` itself.
    public static func itemCalls(_ link: any ClipboardGuestItemLink) -> any ClipboardItemLink { link }
    /// Nowhere.
    public static func runReports(_ reports: Void) -> ClipboardEndReports? { nil }

    /// Tells the host the refusal `event` carries over `link`, and logs whether it was told; with no link, nothing is
    /// told.
    @MainActor
    public static func raise(_ event: ClipboardEndEvent, over link: Link?, reports: Void, logger: KernovaLogger) {
        assert(event.hostReport == nil, "a guest's end raised \(event), which only the host's end raises")
        guard let refusal = event.refusal else { return }
        let named = String(describing: refusal)
        guard let link else {
            return logger.log(
                .notice, "The clipboard raised \(named, privacy: .public) with no connection to the host: not told")
        }
        link.tellRefusal(refusal) { error in
            guard let error else {
                return logger.log(.notice, "Opened a refusal to the host: \(named, privacy: .public)")
            }
            logger.log(
                .notice,
                "The host was not told \(named, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }
}

/// What started a read of a side's clipboard to offer it.
public enum ClipboardOfferTrigger: Sendable, Equatable {
    /// The poll saw a copy.
    case copy
    /// This side's user gave the command.
    case command
    /// The host asked for this side's clipboard.
    case request
}

/// What a read of a side's clipboard came to.
public enum ClipboardReadOutcome: Sendable, Equatable {
    /// It is offered, but for `skipped` of its items, each naming a file that is gone or could not be read.
    case offered(skipped: Int)
    /// The clipboard is empty, or marked transient or auto-generated.
    case nothingToCopy
    /// The clipboard holds items, none of them anything an offer carries, and none naming a file that is
    /// gone or could not be read.
    case nothingCarriable
    /// Nothing the clipboard holds could be read: its items name files, none of which could be read, and hold nothing
    /// else, or what holds it did not answer.
    case unreadable
    /// The clipboard holds this end's publication of the far side's offer, which the far side holds already.
    case heldByFarSide
    /// Nothing was offered: the clipboard moved on before the read landed, a newer read replaced it, or what it
    /// would answer — the connection, the setting, this side's right to offer, the request — ended first.
    case superseded
}

/// What a ``ClipboardEnd`` did, which its owner shows or logs; the end raises each event's ``refusal`` and reports
/// its ``hostReport`` itself.
public enum ClipboardEndEvent: Sendable, Equatable {
    /// A connection carries the clipboard from now on, or — not `connected` — none does.
    case linkChanged(connected: Bool)
    /// A read of this side's clipboard began; its ``readEnded(_:_:)`` follows once.
    case readBegan(ClipboardOfferTrigger)
    /// A read of this side's clipboard ended.
    case readEnded(ClipboardOfferTrigger, ClipboardReadOutcome)
    /// The trigger offers nothing, and nothing is read: the gate does not admit it, or this side may not offer.
    case notAdmitted(ClipboardOfferTrigger)
    /// The far side's offer was published on this side's clipboard, or not, as the outcome says.
    case published(ClipboardOfferPublishOutcome)
    /// This side's publication of the far side's offer was withdrawn, leaving what the retraction says, because the
    /// offer ended so.
    case retracted(ClipboardRetraction, ClipboardItemExchange.RemoteEnding)
    /// The host: nothing the guest offered for its request was taken, and why.
    case requestRefused(ClipboardItemExchange.RequestRefusal)
    /// A pull of this side's offer was served.
    case served
    /// A pull of the far side's offer landed here.
    case landed
    /// Something on this side asked for this side's publication of the far side's offer, and the platform did not take
    /// the bytes.
    case askRefused
    /// The host: the guest told it a refusal the guest's end raised.
    case refusalTold(ClipboardRefusalValue)
}

extension ClipboardEndEvent {
    /// The refusal this end raised with this event, one either end can raise; nil for an event that raises none.
    ///
    /// A read that finds nothing an offer carries raises none: it says so only to the command that asked for it
    /// (``hostReport``). Neither does a read unreadable that answers the host's request, whose `READ_FAILED` answer
    /// tells the host (``requestRefused(_:)``). A failed pull ends its run's readout at the host failed, which reports
    /// it — the host's own pull, or its serve of the guest's; a retraction is logged, never reported.
    var refusal: ClipboardRefusalValue? {
        switch self {
        case .readEnded(_, .offered(let skipped)) where skipped > 0:
            .copyItemsSkipped(count: skipped)
        case .readEnded(.copy, .unreadable), .readEnded(.command, .unreadable):
            .copyUnreadable
        case .published(.writtenWithoutFiles(let count, let limitBytes)):
            .offerFilesLeftOut(count: count, limitBytes: limitBytes)
        case .published(.tooLarge(let limitBytes)):
            .offerTooLarge(limitBytes: limitBytes)
        case .published(.writeFailed):
            .offerNotPublished
        case .published(.filesNotPublished(let count, let absence, _)):
            .offerFilesNotPublished(count: count, absence: absence)
        case .askRefused:
            .offerAskRefused
        case .linkChanged, .readBegan, .readEnded, .notAdmitted, .published, .retracted, .requestRefused, .served,
            .landed, .refusalTold:
            nil
        }
    }

    /// What the host reports of this event besides a ``refusal``, the gesture it ended and why: its commands'
    /// refusals, which only the host raises — a guest has no command, and the host hears its own request's answer
    /// as ``requestRefused(_:)`` — and each refusal the guest told it. Nil for an event that carries none.
    var hostReport: (gesture: ClipboardTransferGesture, failure: ClipboardTransferFailure)? {
        switch self {
        case .readEnded(.command, .nothingToCopy), .readEnded(.command, .nothingCarriable):
            (.forward, .nothingToCopy)
        case .requestRefused(.nothingToCopy):
            (.copy, .nothingToCopy)
        case .requestRefused(.unreadable):
            (.copy, .itemsUnreadable)
        case .requestRefused(.failed):
            (.copy, .transferFailed)
        case .refusalTold(let refusal):
            refusal.reported(raisedBy: .guest)
        case .linkChanged, .readBegan, .readEnded, .notAdmitted, .published, .retracted, .served, .landed,
            .askRefused:
            nil
        }
    }
}

extension ClipboardRefusalValue {
    /// How the host reports this refusal, raised by `side`'s end: the gesture it ended, in the host's frame — this
    /// Mac's clipboard offered to the guest is `.forward`, the guest's written here `.copy` — and why.
    func reported(
        raisedBy side: ClipboardItemExchange.Side
    ) -> (gesture: ClipboardTransferGesture, failure: ClipboardTransferFailure) {
        // The raising side's own copy, and the far side's copy it published.
        let (ownCopy, farCopy): (ClipboardTransferGesture, ClipboardTransferGesture) =
            switch side {
            case .host: (.forward, .copy)
            case .guest: (.copy, .forward)
            }
        return switch self {
        case .copyItemsSkipped(let count): (ownCopy, .itemsSkipped(count: count))
        case .copyUnreadable: (ownCopy, .itemsUnreadable)
        case .offerFilesLeftOut(let count, let limitBytes):
            (farCopy, .filesLeftOut(count: count, limitBytes: limitBytes))
        case .offerTooLarge(let limitBytes): (farCopy, .tooLarge(limitBytes: limitBytes))
        case .offerNotPublished: (farCopy, .transferFailed)
        case .offerAskRefused: (farCopy, .askRefused)
        case .offerFilesNotPublished(let count, let absence): (farCopy, .filesNotPublished(count: count, absence))
        }
    }
}
#endif
