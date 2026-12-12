import Foundation
import KernovaClipboardItems

/// A Mac pasteboard as a clipboard end's ``PlatformClipboard``, over the one watch of it in this process, the
/// publisher that writes the far side's offers to it, and the ledger of every write of this process.
///
/// Several ends share one pasteboard on the host, one per VM. The watch calls each poll's observers in turns
/// (``ClipboardPasteboardWatch/Turn``), so every end's standing write, its holdings' sources and the grants kept for
/// what was read hear the change before any read that poll starts.
@MainActor
public final class NSPasteboardClipboard: PlatformClipboard {
    public let vocabulary: any ClipboardTypeVocabulary = PasteboardTypeVocabulary()

    private let pasteboard: any ClipboardPasteboard
    private let publisher: ClipboardPasteboardPublisher

    /// `pasteboard`, its writes' providers held by `providerRegistry` and recorded in `ledger`.
    public init(
        pasteboard: any ClipboardPasteboard,
        providerRegistry: LazyClipboardProviderRegistry = .shared, ledger: ClipboardWriteLedger = .shared
    ) {
        self.pasteboard = pasteboard
        publisher = ClipboardPasteboardPublisher(
            pasteboard: pasteboard, providerRegistry: providerRegistry, ledger: ledger)
    }

    public var generation: ClipboardGeneration { pasteboard.generation }

    public var holdsOwnWrite: Bool { publisher.lastWriteChangeCount == pasteboard.changeCount }

    public var glance: ClipboardGlance { ClipboardSnapshotPolicy.glance(of: pasteboard.items) }

    public var onAskRefused: (@MainActor () -> Void)? {
        get { publisher.onAskRefused }
        set { publisher.onAskRefused = newValue }
    }

    /// Polls the pasteboard for `changed`, in the watch's ``ClipboardPasteboardWatch/Turn/newCopies`` turn.
    public func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        ClipboardPasteboardWatch.observe(pasteboard, in: .newCopies, changed)
    }

    /// What the pasteboard holds (``ClipboardPasteboardReader/readCopy(from:publisher:sizeOf:)``). The grants reading
    /// it took are kept while the pasteboard still holds the generation the read read
    /// (``PasteboardFileAccess/keepWhileStanding()``), whatever becomes of the holding.
    public func read() async -> ClipboardReading {
        let copy = await ClipboardPasteboardReader.readCopy(from: pasteboard, publisher: publisher)
        copy.fileAccess?.keepWhileStanding()
        return copy.reading
    }

    public func publish(
        _ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        publisher.publish(publication, onReleased: released)
    }

    /// Withdraws as ``ClipboardPasteboardPublisher/retractWrite(servingOffer:withdrawing:)`` does: what is left is
    /// written again as data.
    public func retract(
        servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal
    ) -> ClipboardRetraction? {
        publisher.retractWrite(servingOffer: token, withdrawing: withdrawal)
    }
}
