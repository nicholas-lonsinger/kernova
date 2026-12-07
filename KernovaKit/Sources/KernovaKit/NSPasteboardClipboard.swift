import Foundation
import KernovaStaging

/// A Mac pasteboard as a clipboard end's ``PlatformClipboard``, over the one watch of it in this process, the
/// publisher that writes the far side's offers to it, and the ledger of every write of this process.
///
/// Several ends share one pasteboard on the host, one per VM. The watch calls each poll's observers in turns
/// (``ClipboardPasteboardWatch/Turn``), so every end's standing write, its holdings' sources and the grants kept for
/// what was read hear the change before any end reads what replaced it.
@MainActor
public final class NSPasteboardClipboard: PlatformClipboard {
    public let vocabulary: any ClipboardTypeVocabulary = PasteboardTypeVocabulary()

    private let pasteboard: any ClipboardPasteboard
    private let publisher: ClipboardPasteboardPublisher
    /// Where a file promise copied here is called in when the far side pulls an offer of it: each read's in a
    /// generation of its own, so every promise one offer called in stays while that offer can serve it.
    private let promiseStaging: ClipboardFileStaging
    private var nextPromiseGeneration: UInt64 = 1

    /// `pasteboard`, its writes' providers held by `providerRegistry` and recorded in `ledger`, calling its copied
    /// promises in under clipboard staging labelled `stagingLabel` under `stagingRoot`.
    public init(
        pasteboard: any ClipboardPasteboard, stagingLabel: String, stagingRoot: ProcessStagingRoot,
        providerRegistry: LazyClipboardProviderRegistry = .shared, ledger: ClipboardWriteLedger = .shared
    ) {
        self.pasteboard = pasteboard
        publisher = ClipboardPasteboardPublisher(
            pasteboard: pasteboard, providerRegistry: providerRegistry, ledger: ledger)
        promiseStaging = ClipboardFileStaging(label: "\(stagingLabel)-promises", root: stagingRoot)
    }

    public var generation: ClipboardGeneration { ClipboardGeneration(pasteboard.changeCount) }

    public var ownGeneration: ClipboardGeneration? { publisher.lastWriteChangeCount.map(ClipboardGeneration.init) }

    public var glance: ClipboardGlance { ClipboardSnapshotPolicy.glance(of: pasteboard.items) }

    public var onPasteRefused: (@MainActor () -> Void)? {
        get { publisher.onPasteRefused }
        set { publisher.onPasteRefused = newValue }
    }

    /// Polls the pasteboard for `changed`, in the watch's ``ClipboardPasteboardWatch/Turn/newCopies`` turn.
    public func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        ClipboardPasteboardWatch.observe(pasteboard, in: .newCopies, changed)
    }

    /// What the pasteboard holds (``ClipboardPasteboardReader/readCopy(from:publisher:promises:promiseDestination:sizeOf:)``),
    /// its promises called in under a staging generation of the read's own. The grants reading it took are kept while
    /// the pasteboard still holds what was read (``PasteboardFileAccess/keepWhileStanding(_:at:)``), whatever becomes
    /// of the holding.
    public func read() async -> ClipboardReading {
        let staging = promiseStaging
        let generation = nextPromiseGeneration
        nextPromiseGeneration += 1
        let readAt = pasteboard.changeCount
        let reading = await ClipboardPasteboardReader.readCopy(
            from: pasteboard, publisher: publisher, promises: pasteboard.filePromiseReceivers,
            promiseDestination: { try staging.reserveScratchDirectory(generation: generation) })
        PasteboardFileAccess.keepWhileStanding(pasteboard, at: readAt)
        return reading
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
