import AppKit
import Foundation
import KernovaLogging
import KernovaSynchronization
import KernovaWire

/// What one pasteboard write of this process was made from: the far side's offer it promises. An offer of the
/// pasteboard holding the write is built from it, never read back through the write's own promises: a promise
/// fired in-process holds the reading thread for as long as its pull takes.
public struct ClipboardWriteSource: Sendable {
    /// The 16-byte token of the far side's offer the write serves, whose end retracts it.
    public let offer: Data
    /// The offer's items, as the far side sent them.
    public let items: [OfferedItem]
    /// The offer marked its content concealed.
    public let concealed: Bool
    /// False when the write left `public.file-url` off every item.
    public let servingFileURLs: Bool
    /// Pulls what the write promises.
    public let puller: any ClipboardItemPulling

    /// A write of the far side's offer `offer` of `items`, promised through `puller`.
    public init(
        offer: Data, items: [OfferedItem], concealed: Bool, servingFileURLs: Bool, puller: any ClipboardItemPulling
    ) {
        self.offer = offer
        self.items = items
        self.concealed = concealed
        self.servingFileURLs = servingFileURLs
        self.puller = puller
    }
}

/// A write of this process standing on a pasteboard: what it serves, which types each item holds as data, and,
/// for one that promised something, what it was made from, for as long as the write stands. It ends at the first
/// poll of its pasteboard's watch to find the change count moved, or when ``end()`` comes first: its source goes,
/// and its end runs, for one that is ``withdrawable``. While it stands, its observation of the watch holds it;
/// everything else holds it weakly.
///
/// It keeps types, never bytes: the pasteboard holds each type as data, so the write keeps no second copy of what
/// it wrote while it stands.
///
/// No provider callback gates the end. AppKit finishes with a provider once a reader has had every type it
/// promised, the write still standing (docs/research/2026-11-04-pasteboard-finished-with-data-provider.md), and
/// tells of another process's replacement only at this process's next use of the pasteboard, however late; a
/// provider fire still running when the write is replaced serves nothing, its bytes refused and the reader given
/// none (docs/research/2026-11-04-pasteboard-replacement-finish-waits-for-next-use.md).
@MainActor
final class ClipboardStandingWrite {
    /// The far side's offer the write serves, which a retraction names; nil for a retraction's own write.
    let servingOffer: Data?
    /// Whether the end of the offer the write serves withdraws from it: an item promises a type, which that end
    /// can serve no more, or is marked concealed, which lives only while the far side still holds it.
    let withdrawable: Bool
    /// The types each item was written with as data.
    let written: [[NSPasteboard.PasteboardType]]
    /// The types each item promises.
    let promised: [[NSPasteboard.PasteboardType]]
    /// Which promised types a reader has had.
    let read = ClipboardReadPromises()
    /// What the write was made from; nil once the write ended, and for one that promised nothing.
    private(set) var source: ClipboardWriteSource?
    /// The publisher that made the write, held while it stands, so whatever must withdraw from the write can.
    private(set) var publisher: ClipboardPasteboardPublisher?
    /// Runs once, when a ``withdrawable`` write ends.
    private var onEnded: (@MainActor () -> Void)?
    private var observation: ClipboardPasteboardWatch.Observation?

    /// A write of `written` and `promised`, made from `source`, which `onEnded` hears end when it is
    /// ``withdrawable``.
    init(
        source: ClipboardWriteSource?, by publisher: ClipboardPasteboardPublisher,
        written: [[NSPasteboard.PasteboardType]], promised: [[NSPasteboard.PasteboardType]],
        onEnded: (@MainActor () -> Void)?
    ) {
        let marker = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.concealedMarkerUTI)
        let promises = promised.contains { !$0.isEmpty }
        withdrawable = promises || written.contains { $0.contains(marker) }
        servingOffer = source?.offer
        self.source = promises ? source : nil
        self.publisher = publisher
        self.written = written
        self.promised = promised
        self.onEnded = withdrawable ? onEnded : nil
    }

    /// Whether any item promises a type.
    var promisesSomething: Bool { promised.contains { !$0.isEmpty } }

    /// Stands on `pasteboard`, which holds the write at its change count now, until that count moves.
    func stand(on pasteboard: any ClipboardWritePasteboard) {
        let changeCount = pasteboard.changeCount
        observation = ClipboardPasteboardWatch.observe(pasteboard, in: .standingWrites) { [self] in
            if pasteboard.changeCount != changeCount { end() }
        }
    }

    /// The items of the write whose staging marker, as `pasteboard`, which holds the write, holds it, names `root`:
    /// each item whose file lands under it (``ClipboardStagingRetirement``).
    func items(landingUnder root: URL, on pasteboard: any ClipboardWritePasteboard) -> Set<Int> {
        let marker = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.stagingRootMarkerUTI)
        return Set(
            written.indices.filter { item in
                written[item].contains(marker)
                    && ClipboardStagingRetirement.lands(
                        pasteboard.data(forType: marker, itemAt: item), underOneOf: [root])
            })
    }

    /// What of the write stays on `pasteboard`, which holds it, once `withdrawal` withdraws its promises
    /// (``ClipboardWithdrawal``) and each item of `goingWhole` goes whole: each item's types to write again as data;
    /// and whether that is all of it, nothing withdrawn. An item that goes is read for nothing.
    func remains(
        after withdrawal: ClipboardWithdrawal, on pasteboard: any ClipboardWritePasteboard, goingWhole: Set<Int> = []
    ) -> (items: [[(type: NSPasteboard.PasteboardType, bytes: Data)]], whole: Bool) {
        let concealed = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.concealedMarkerUTI)
        var whole = true
        let items = written.indices.compactMap { item -> [(type: NSPasteboard.PasteboardType, bytes: Data)]? in
            guard !goingWhole.contains(item), !written[item].contains(concealed) else {
                whole = false
                return nil
            }
            let kept = withdrawal == .unread ? read.data(on: pasteboard, item: item) : []
            let withdrawn = promised[item].filter { type in !kept.contains { $0.type == type } }
            whole = whole && withdrawn.isEmpty
            guard !withdrawn.contains(where: { PasteboardTypeIdentity($0.rawValue).isFileReference }) else {
                return nil
            }
            let data = Self.data(of: written[item], item: item, on: pasteboard) + kept
            return ClipboardPasteboardPublisher.holdsContent(data) ? data : nil
        }
        return (items, whole)
    }

    /// The bytes item `item` holds on `pasteboard` as each of `types`, which it holds as data.
    private static func data(
        of types: [NSPasteboard.PasteboardType], item: Int, on pasteboard: any ClipboardWritePasteboard
    ) -> [(type: NSPasteboard.PasteboardType, bytes: Data)] {
        types.compactMap { type in pasteboard.data(forType: type, itemAt: item).map { (type, $0) } }
    }

    /// The write no longer stands.
    func end() {
        observation?.cancel()
        observation = nil
        source = nil
        publisher = nil
        let ended = onEnded
        onEnded = nil
        ended?()
    }
}

/// The promised types of one write a reader has had, item by item: once a provider's bytes are taken, the
/// pasteboard holds them as data while the write stands, so a reader has them whatever becomes of the offer.
/// Providers record here on whatever thread they fire.
final class ClipboardReadPromises: Sendable {
    private let types = Locked<[Int: [NSPasteboard.PasteboardType]]>([:])

    /// The pasteboard took a provider's bytes of `type` for item `item`.
    func provided(_ type: NSPasteboard.PasteboardType, item: Int) {
        types.withLock { types in
            if types[item]?.contains(type) != true { types[item, default: []].append(type) }
        }
    }

    /// What `pasteboard` holds of each type of item `item` a reader had, in the order they were read.
    func data(
        on pasteboard: any ClipboardWritePasteboard, item: Int
    ) -> [(type: NSPasteboard.PasteboardType, bytes: Data)] {
        let read = types.withLock { $0[item] ?? [] }
        return read.compactMap { type in pasteboard.data(forType: type, itemAt: item).map { (type, $0) } }
    }
}

/// The latest write this process made to each pasteboard, whichever publisher made it, and — while it stands, for
/// one that promised something — what it was made from: every publisher of one process records here, so a read
/// of one VM's write never fires that VM's promise in another's offer, and a staging root's end reaches whichever
/// write's files land in it.
@MainActor
public final class ClipboardWriteLedger {
    /// The process's ledger, matching the one `NSPasteboard.general` every write targets.
    public nonisolated static let shared = ClipboardWriteLedger()

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "ClipboardWriteLedger")

    private struct Entry {
        weak var pasteboard: AnyObject?
        let changeCount: Int
        weak var write: ClipboardStandingWrite?
        weak var publisher: ClipboardPasteboardPublisher?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    /// An empty ledger; the process's own is ``shared``.
    public nonisolated init() {}

    /// Records that `publisher` wrote `pasteboard` last, which at its change count now holds `write`; nil when
    /// that write promises nothing, or failed.
    func record(
        _ write: ClipboardStandingWrite?, by publisher: ClipboardPasteboardPublisher,
        on pasteboard: any ClipboardWritePasteboard
    ) {
        entries = entries.filter { $0.value.pasteboard != nil && $0.value.publisher != nil }
        entries[ObjectIdentifier(pasteboard)] = Entry(
            pasteboard: pasteboard, changeCount: pasteboard.changeCount, write: write, publisher: publisher)
    }

    /// What the write `pasteboard` holds was made from, and the publisher that made it, while it holds a write of
    /// this process that promised something and that nothing has replaced since.
    public func standingWrite(
        on pasteboard: any ClipboardReadPasteboard
    ) -> (source: ClipboardWriteSource, publisher: ClipboardPasteboardPublisher)? {
        guard let entry = entries[ObjectIdentifier(pasteboard)], entry.pasteboard === pasteboard,
            entry.changeCount == pasteboard.changeCount, let write = entry.write, let source = write.source,
            let publisher = write.publisher
        else { return nil }
        return (source, publisher)
    }

    /// Withdraws, whole, every item of a write of this process that a pasteboard still holds and whose file lands
    /// under `root`, each through the publisher that wrote it
    /// (``ClipboardPasteboardPublisher/withdrawItems(landingUnder:)``): the root is being given up.
    func withdrawItems(landingUnder root: URL) {
        for publisher in entries.values.compactMap(\.publisher) {
            guard let retraction = publisher.withdrawItems(landingUnder: root) else { continue }
            Self.logger.log(
                .notice,
                "Withdrew the clipboard items whose files are in the staging this process leaves\(retraction == .keptPart ? ", the rest kept" : "", privacy: .public)"
            )
        }
    }
}
