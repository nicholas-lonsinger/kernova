import AppKit
import Foundation
import KernovaPasteboard

/// One in-memory pasteboard item: the types it declares, in fidelity order, and
/// the bytes it hands over for each.
///
/// A type declared with no bytes behind it models a lazy provider that declines
/// to vend — the case a reader must tell apart from one that never declared the
/// type at all. An item fetched from a pasteboard that has since moved on
/// declares and vends nothing, as an `NSPasteboardItem` fetched before a change
/// does (docs/research/2026-11-18-pasteboard-file-grants.md, observation 13).
public struct FakePasteboardItem: ClipboardPasteboardItemReading, Sendable {
    private let declared: [NSPasteboard.PasteboardType]
    private let bytes: [NSPasteboard.PasteboardType: Data]
    private let onRead: (@Sendable (NSPasteboard.PasteboardType) -> Void)?
    private let standing: @Sendable () -> Bool

    /// The types this item declares, in fidelity order.
    public var types: [NSPasteboard.PasteboardType] { standing() ? declared : [] }

    /// Creates an item holding `representations`, in the order given.
    public init(_ representations: [(type: NSPasteboard.PasteboardType, data: Data)]) {
        declared = representations.map(\.type)
        bytes = Dictionary(representations.map { ($0.type, $0.data) }, uniquingKeysWith: { _, latest in latest })
        onRead = nil
        standing = { true }
    }

    /// Creates an item declaring `types` while serving only what `bytes` holds, telling `onRead` of every read of one,
    /// for as long as `standing` answers that its pasteboard still holds what it was fetched from.
    public init(
        types: [NSPasteboard.PasteboardType], bytes: [NSPasteboard.PasteboardType: Data],
        onRead: (@Sendable (NSPasteboard.PasteboardType) -> Void)? = nil,
        standing: @escaping @Sendable () -> Bool = { true }
    ) {
        declared = types
        self.bytes = bytes
        self.onRead = onRead
        self.standing = standing
    }

    /// The bytes staged for `type`, or `nil` when the item vends none.
    public func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        guard standing() else { return nil }
        onRead?(type)
        return bytes[type]
    }

    /// The bytes staged for `type` read as UTF-8, or `nil` when there are none.
    public func string(forType type: NSPasteboard.PasteboardType) -> String? {
        guard standing() else { return nil }
        onRead?(type)
        return bytes[type].flatMap { String(data: $0, encoding: .utf8) }
    }
}
