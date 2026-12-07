import AppKit
import Foundation
import KernovaClipboardItems
import KernovaKit
import KernovaLogging
import KernovaStaging

/// How a process's clipboard staging is given up — the process ending, and the next launch removing what it left:
/// every pasteboard item whose file lands in it goes whole first, on the main actor, so no item a write placed ever
/// names a staged file that is gone.
///
/// Every item a write promises a file in carries, as data, a marker naming the staging root its file lands under
/// (``marker(landingUnder:)``), and that marker alone decides: an item whose marker names a root being given up goes,
/// whether or not its file was ever provided, and no item's `public.file-url` is read to decide it.
///
/// - This process's own staging, as the process ends (``processEnding(_:)``): through the publisher whose write the
///   pasteboard still holds, which knows which of its types are data, so none of its promises is fired.
/// - An exited process's (``retireAbandoned(_:then:)``): nothing of that process's is left to ask, so the items of
///   the pasteboard itself are read — their types and markers, which take no sandbox grant of the files they name
///   (docs/research/2026-11-30-pasteboard-grantless-reads-and-dead-promises.md).
struct ClipboardStagingRetirement: StagedContentRetirement {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "ClipboardStagingRetirement")

    private let ledger: ClipboardWriteLedger
    private let pasteboard: @MainActor @Sendable () -> any ClipboardPasteboard

    /// Retirement withdrawing what the writes `ledger` records name, and what `pasteboard` holds of an exited
    /// process's: the general pasteboard, which is the one another process can have left a write on.
    init(
        ledger: ClipboardWriteLedger = .shared,
        pasteboard: @escaping @MainActor @Sendable () -> any ClipboardPasteboard = { NSPasteboard.general }
    ) {
        self.ledger = ledger
        self.pasteboard = pasteboard
    }

    /// The marker an item whose file lands under `root` carries as data: its type, and the root's name.
    static func marker(landingUnder root: ProcessStagingRoot) -> (type: String, bytes: Data) {
        (ClipboardSnapshotPolicy.stagingRootMarkerUTI, Data(root.url.lastPathComponent.utf8))
    }

    /// Whether an item whose marker holds `bytes` has its file land under one of `roots`; false for an item with no
    /// marker.
    static func lands(_ bytes: Data?, underOneOf roots: [URL]) -> Bool {
        guard let bytes else { return false }
        let name = String(decoding: bytes, as: UTF8.self)
        return roots.contains { $0.lastPathComponent == name }
    }

    /// Withdraws every item of the pasteboard whose file lands under one of `roots`, on the main actor, then runs
    /// `remove` off it.
    func retireAbandoned(_ roots: [URL], then remove: @escaping @Sendable () -> Void) {
        let pasteboard = pasteboard
        MainActorBridge.async {
            if let retraction = Self.withdrawItems(of: pasteboard(), landingUnder: roots) {
                Self.logger.log(
                    .notice,
                    "Withdrew the clipboard items naming an exited process's staging\(retraction == .keptPart ? ", the rest kept" : "", privacy: .public)"
                )
            }
            DispatchQueue.global(qos: .utility).async(execute: remove)
        }
    }

    /// Withdraws every item a write of this process marks with `root`, now.
    @MainActor func processEnding(_ root: URL) {
        ledger.withdrawItems(landingUnder: root)
    }

    /// Withdraws, whole, every item of `pasteboard` whose marker names one of `roots`, writing every other item again
    /// as the data it holds and leaving out one holding nothing but markers; nil when no item's does, which changes
    /// nothing and reads nothing but each item's types and marker.
    ///
    /// The only `public.file-url`s it reads are the kept items', as they are written again: into the access every
    /// read of the generation shares (``PasteboardFileAccess``), held until the generation is replaced, so each grant
    /// one of them takes goes back once, when no read can reach that generation any more.
    @MainActor static func withdrawItems(
        of pasteboard: any ClipboardPasteboard, landingUnder roots: [URL]
    ) -> ClipboardRetraction? {
        let marker = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.stagingRootMarkerUTI)
        let items = pasteboard.items
        let going = Set(
            items.indices.filter { index in
                items[index].types.contains(marker) && lands(items[index].data(forType: marker), underOneOf: roots)
            })
        guard !going.isEmpty else { return nil }
        let access = PasteboardFileAccess.reading(pasteboard, at: pasteboard.changeCount)
        return withExtendedLifetime(access) {
            let kept = items.indices.compactMap { index -> [(type: NSPasteboard.PasteboardType, bytes: Data)]? in
                guard !going.contains(index) else { return nil }
                let item = items[index]
                let data = item.types.compactMap { type -> (type: NSPasteboard.PasteboardType, bytes: Data)? in
                    let bytes =
                        type == .fileURL
                        ? access.fileURL(ofItem: index, item).map { Data($0.utf8) } : item.data(forType: type)
                    return bytes.map { (type, $0) }
                }
                return ClipboardPasteboardPublisher.holdsContent(data) ? data : nil
            }
            guard !kept.isEmpty else {
                pasteboard.clearContents()
                return .cleared
            }
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            guard pasteboard.writeItems(kept.map { ClipboardWriteItem(data: $0, promised: [], provider: nil) }) else {
                return .cleared
            }
            return .keptPart
        }
    }
}
