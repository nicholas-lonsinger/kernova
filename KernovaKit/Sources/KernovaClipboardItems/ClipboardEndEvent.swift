#if canImport(Darwin) || os(Linux)
import KernovaAgentCore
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

/// Which end a ``ClipboardEnd`` is, and the link a connection gives it, fixed by its type.
public protocol ClipboardEndRole {
    /// The calls of the connection this end runs over.
    associatedtype Link: Sendable
    /// The end its exchange is.
    static var side: ClipboardItemExchange.Side { get }
    /// `link`'s item calls, the ones every end makes.
    static func itemCalls(_ link: Link) -> any ClipboardItemLink
}

/// The host's end, whose user's commands offer the Mac's clipboard and ask for the guest's.
public enum ClipboardHost: ClipboardEndRole {
    /// A link that can ask the guest for its clipboard.
    public typealias Link = any ClipboardHostItemLink
    /// ``ClipboardItemExchange/Side/host``.
    public static var side: ClipboardItemExchange.Side { .host }
    /// `link` itself.
    public static func itemCalls(_ link: any ClipboardHostItemLink) -> any ClipboardItemLink { link }
}

/// A guest agent's end, which has no command of its own: it answers the host's request for its clipboard.
public enum ClipboardGuest: ClipboardEndRole {
    /// A link of the item calls alone.
    public typealias Link = any ClipboardItemLink
    /// ``ClipboardItemExchange/Side/guest``.
    public static var side: ClipboardItemExchange.Side { .guest }
    /// `link` itself.
    public static func itemCalls(_ link: any ClipboardItemLink) -> any ClipboardItemLink { link }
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
    /// The clipboard's items name files, none of which could be read, and hold nothing else.
    case unreadable
    /// The clipboard holds this end's publication of the far side's offer, which the far side holds already.
    case heldByFarSide
    /// Nothing was offered: the clipboard moved on before the read landed, a newer read replaced it, or what it
    /// would answer — the connection, the setting, this side's right to offer, the request — ended first.
    case superseded
}

/// What a ``ClipboardEnd`` did, which its owner shows or logs; the end reports each event's ``refusal`` itself.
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
    /// The platform refused a paste's bytes of this side's publication of the far side's offer.
    case pasteRefused
}

extension ClipboardEndEvent {
    /// The refusal this event reports, the gesture it ended and why; nil for one that reports none.
    ///
    /// This side's clipboard is offered as `.forward` whether a copy or a command offered it; the far side's
    /// arrives as `.copy` whether passthrough or a command brought it. A read that finds nothing an offer
    /// carries says so only to the command that asked for it, so only the host reports it: a guest has no command,
    /// and the host hears its own request's answer as ``requestRefused(_:)``. A failed pull ends its paste's
    /// readout failed, which reports it; a retraction is logged, never reported.
    var refusal: (gesture: ClipboardTransferGesture, failure: ClipboardTransferFailure)? {
        switch self {
        case .readEnded(_, .offered(let skipped)) where skipped > 0:
            (.forward, .itemsSkipped(count: skipped))
        case .readEnded(_, .unreadable):
            (.forward, .itemsUnreadable)
        case .readEnded(.command, .nothingToCopy), .readEnded(.command, .nothingCarriable):
            (.forward, .nothingToCopy)
        case .published(.writtenWithoutFiles(let count, let limitBytes)):
            (.copy, .filesLeftOut(count: count, limitBytes: limitBytes))
        case .published(.tooLarge(let limitBytes)):
            (.copy, .tooLarge(limitBytes: limitBytes))
        case .published(.writeFailed):
            (.copy, .transferFailed)
        case .requestRefused(.nothingToCopy):
            (.copy, .nothingToCopy)
        case .requestRefused(.unreadable):
            (.copy, .itemsUnreadable)
        case .requestRefused(.failed):
            (.copy, .transferFailed)
        case .pasteRefused:
            (.paste, .transferFailed)
        case .linkChanged, .readBegan, .readEnded, .notAdmitted, .published, .retracted, .served, .landed:
            nil
        }
    }
}
#endif
