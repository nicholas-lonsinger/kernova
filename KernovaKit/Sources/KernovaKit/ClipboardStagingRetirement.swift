import AppKit
import Foundation
import KernovaLogging

/// How a process's clipboard staging is given up — the process ending, and the next launch removing what it left:
/// every pasteboard item whose file is in it is withdrawn whole first, on the main actor, so no item a write of this
/// side placed ever names a staged file that is gone.
///
/// - This process's own staging, as the process ends (``processEnding(_:)``): the withdrawal goes through the
///   publisher whose write the pasteboard still holds, which knows which of its types are data, so none of its
///   promises is fired.
/// - An exited process's (``retireAbandoned(_:then:)``): nothing of that process's is left to ask, so the items of
///   the pasteboard itself are read. Every item a write promises a file in carries, as data, a marker naming the
///   staging root its file lands under (``marker(landingUnder:)``), so the markers alone decide which items go: the
///   first read of an item's `public.file-url` in a pasteboard generation takes a sandbox grant from a budget the
///   whole process shares (docs/research/2026-11-18-pasteboard-file-grants.md).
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

    /// Withdraws every item a write of this process names under `root` with, now.
    @MainActor func processEnding(_ root: URL) {
        ledger.withdrawItems(namingFilesUnder: [root])
    }

    /// Withdraws, whole, every item of `pasteboard` whose marker names one of `roots` and that names its file,
    /// writing every other item again as the data it holds, and leaving out one holding nothing but markers; nil when
    /// none is withdrawn, which changes nothing. An item whose file promise was never provided names no file, and
    /// stays.
    ///
    /// It reads the `public.file-url` of a marked item, and of a kept item as it is written again, into the access
    /// every read of the generation shares (``PasteboardFileAccess``), and only in a call that replaces the
    /// generation: a marked item's read that names a file withdraws it. So each grant a read takes goes back once,
    /// as that access is let go, and no read of a generation still standing finds it gone.
    @MainActor static func withdrawItems(
        of pasteboard: any ClipboardPasteboard, landingUnder roots: [URL]
    ) -> ClipboardRetraction? {
        let names = Set(roots.map(\.lastPathComponent))
        let marker = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.stagingRootMarkerUTI)
        let items = pasteboard.items
        let marked = items.indices.filter { index in
            items[index].types.contains(marker)
                && items[index].data(forType: marker).map { names.contains(String(decoding: $0, as: UTF8.self)) }
                    == true
        }
        guard !marked.isEmpty else { return nil }
        let access = PasteboardFileAccess.reading(pasteboard, at: pasteboard.changeCount)
        return withExtendedLifetime(access) {
            let withdrawn = Set(marked.filter { access.fileURL(ofItem: $0, items[$0]) != nil })
            guard !withdrawn.isEmpty else { return nil }
            let kept = items.indices.compactMap { index -> [(type: NSPasteboard.PasteboardType, bytes: Data)]? in
                guard !withdrawn.contains(index) else { return nil }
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
