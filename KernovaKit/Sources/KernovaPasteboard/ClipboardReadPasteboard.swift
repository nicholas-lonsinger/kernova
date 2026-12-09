import AppKit
import Foundation
import KernovaClipboardItems
import KernovaKit

/// The reads one pasteboard item answers, item-scoped rather than resolved
/// across the pasteboard: an intake decides a file copy from *every* item's own
/// URLs while taking its inline snapshot from item 0 alone, which
/// `NSPasteboard`'s own "first item that contains the type" reads cannot
/// express.
public protocol ClipboardPasteboardItemReading {
    /// This item's types, in fidelity order.
    var types: [NSPasteboard.PasteboardType] { get }

    /// This item's bytes for `type`, or `nil` when it vends none.
    func data(forType type: NSPasteboard.PasteboardType) -> Data?

    /// This item's `type` read as a string, or `nil` when it vends none.
    func string(forType type: NSPasteboard.PasteboardType) -> String?
}

extension NSPasteboardItem: ClipboardPasteboardItemReading {}

/// The read half of an `NSPasteboard`, paired with ``ClipboardWritePasteboard``.
public protocol ClipboardReadPasteboard: AnyObject {
    /// Monotonically increasing count of the pasteboard's changes of
    /// ownership: a copy moves it as it takes the pasteboard, before it
    /// declares or writes anything there.
    var changeCount: Int { get }

    /// Every item currently on the pasteboard, in order; empty when it holds
    /// nothing.
    var items: [any ClipboardPasteboardItemReading] { get }

    /// The file promises the pasteboard holds, as
    /// `readObjects(forClasses: [NSFilePromiseReceiver.self])` returns them.
    @MainActor var filePromiseReceivers: [any FilePromiseReceiving] { get }

    /// What holds the grants of access to files that reading this pasteboard's `public.file-url`s takes
    /// (``PasteboardFileAccess``).
    var fileGrants: SandboxFileGrants { get }
}

extension ClipboardReadPasteboard {
    /// What the pasteboard holds now, as a clipboard generation: its change count, then how many items it holds and
    /// the types its first item declares, the one item a type added at the same count lands in
    /// (`addTypes(_:owner:)`, `setData(_:forType:)`). The count is read first, so a copy landing between the reads
    /// leaves a generation no later one equals. Nothing here moves when the bytes of a declared type arrive, nor when
    /// a promise's receiver sets the pasteboard's paste location (docs/research/2026-12-09-pasteboard-copy-stages.md).
    var generation: ClipboardGeneration {
        let count = changeCount
        let items = items
        return ClipboardGeneration(
            count, items: items.count, declaring: (items.first?.types ?? []).map(\.rawValue))
    }
}

extension NSPasteboard: ClipboardReadPasteboard {
    /// The pasteboard's items, or none when it is empty or cannot vend them.
    public var items: [any ClipboardPasteboardItemReading] { pasteboardItems ?? [] }

    /// The pasteboard's file promises, as `readObjects` returns them.
    @MainActor public var filePromiseReceivers: [any FilePromiseReceiving] {
        readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    }

    /// This process's grants.
    public var fileGrants: SandboxFileGrants { .shared }
}

/// Both halves of a pasteboard: the one a clipboard end polls for the user's
/// copies and writes its peer's offers to.
public protocol ClipboardPasteboard: ClipboardReadPasteboard, ClipboardWritePasteboard {}

extension NSPasteboard: ClipboardPasteboard {}
