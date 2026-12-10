import AppKit
import Foundation
import KernovaClipboardItems
import KernovaStaging
import KernovaTestSupport
import KernovaWire

@testable import KernovaPasteboard

/// A paired side over the Mac's clipboard: ``NSPasteboardClipboard`` over a ``FakePasteboard`` its test alone polls,
/// with a provider registry and a ledger of its own, whose copies carry a pasteboard type naming them.
@MainActor
final class PasteboardPairedClipboard: PairedClipboard {
    let pasteboard = FakePasteboard(pollsOnlyWhenTold: true)
    let clipboard: any PlatformClipboard

    private static let typePrefix = "com.kernova.test.copy."

    init(label: String, staging: ProcessStagingRoot) {
        clipboard = NSPasteboardClipboard(
            pasteboard: pasteboard, stagingLabel: label, stagingRoot: staging,
            providerRegistry: LazyClipboardProviderRegistry(), ledger: ClipboardWriteLedger())
    }

    var holding: PairedClipboardHolding {
        let promised = pasteboard.promisedTypesByItem
        if !promised.isEmpty { return .write(Self.names(promised.flatMap { $0 })) }
        if pasteboard.dataByItem.contains(where: { !$0.isEmpty }) { return .data }
        let types = pasteboard.items.flatMap(\.types)
        return types.isEmpty ? .nothing : .user(Self.names(types))
    }

    func copy(_ name: String) {
        pasteboard.setItem([(type: Self.type(naming: name), data: Data(name.utf8))])
    }

    /// The type of the one flavor of the copy `name` names.
    static func type(naming name: String) -> NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType(typePrefix + name)
    }

    /// A tick of the pasteboard's watch.
    func notifyChange() {
        ClipboardPasteboardWatch.pollForTesting(pasteboard)
    }

    /// Fires the provider of the pasteboard's first promised type, as a paste does.
    func paste() async throws -> Data? {
        let board = pasteboard
        guard let type = board.promisedTypes.first else { return nil }
        return try await offCooperativePool { board.invokeProvider(forType: type) }
    }

    static func copyName(of type: TypeDescriptor) -> String {
        name(NSPasteboard.PasteboardType(type.appleUTI ?? ""))
    }

    private static func names(_ types: [NSPasteboard.PasteboardType]) -> String {
        types.map(name).joined(separator: "+")
    }

    private static func name(_ type: NSPasteboard.PasteboardType) -> String {
        type.rawValue.hasPrefix(typePrefix) ? String(type.rawValue.dropFirst(typePrefix.count)) : type.rawValue
    }
}
