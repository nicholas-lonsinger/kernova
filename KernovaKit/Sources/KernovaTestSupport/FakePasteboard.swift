import AppKit
import Foundation
import KernovaKit
import KernovaPasteboard
import KernovaSynchronization

/// In-memory ``ClipboardPasteboard`` over ``FakeWritePasteboard``.
///
/// The write half — promise registration and the OS-fires-a-provider seam — is
/// the shared double both ends of the wire use. Added here: the read half, and
/// the resident setup
/// (`setItem`/`setItems`/`setString`) that models a *user* copying, another
/// process's write, which an outbound poll reads, whole or in the stages a
/// copy reaches the pasteboard in (``takeFromAnotherProcess()``). A promise
/// write leaves no resident bytes; a fired provider's bytes are what its item
/// serves from afterwards, as a real `NSPasteboardItem` retains them.
///
/// Thread-safe: ``invokeProvider(forType:itemIndex:)`` blocks its calling thread
/// until the lazy pull behind the promise resolves, so it runs off the test's
/// main actor.
public final class FakePasteboard: ClipboardPasteboard, Sendable {
    private struct State: Sendable {
        /// Resident items — a user's own copy, one entry per pasteboard item; a type with no data is declared and
        /// not yet written.
        var residents: [[(type: NSPasteboard.PasteboardType, data: Data?)]] = []
        /// Bytes a fired provider resolved, which a promised item serves from.
        var resolved: [NSPasteboard.PasteboardType: Data] = [:]
        /// Every type a resident item was read for, in order.
        var reads: [NSPasteboard.PasteboardType] = []
    }

    private let writer = FakeWritePasteboard()
    private let state = Locked(State())
    /// Whether only the test polls it (``ClipboardTestPolledPasteboard``).
    public let pollsOnlyWhenToldForTesting: Bool
    /// The grants reading a resident item's `public.file-url` takes, as ``FakeSandbox/read(fileURL:ofItem:at:)``
    /// says.
    public let sandbox = FakeSandbox()

    /// Creates an empty pasteboard double, which no timer polls when `pollsOnlyWhenTold`: its test polls it.
    public init(pollsOnlyWhenTold: Bool = false) {
        pollsOnlyWhenToldForTesting = pollsOnlyWhenTold
    }

    /// Fires after every mutation; await it instead of polling.
    public var changed: AsyncGate { writer.changed }

    /// The write half's change count, which every write and staging call bumps.
    public var changeCount: Int { writer.changeCount }

    /// The pasteboard's items: a standing promise's, which serve only what a
    /// fired provider has already resolved, or the user's own copy.
    public var items: [any ClipboardPasteboardItemReading] {
        let promised = writer.promisedTypesByItem
        let state = self.state
        guard promised.isEmpty else {
            let bytes = state.withLock { $0.resolved }
            return zip(promised, writer.dataByItem).map { types, data in
                FakePasteboardItem(
                    types: Array(data.keys) + types,
                    bytes: bytes.merging(data, uniquingKeysWith: { _, written in written }))
            }
        }
        let writer = writer
        let sandbox = sandbox
        let fetchedAt = writer.changeCount
        return state.withLock { $0.residents }.enumerated().map { index, representations in
            let written = Dictionary(
                representations.compactMap { representation in representation.data.map { (representation.type, $0) } },
                uniquingKeysWith: { _, latest in latest })
            let file = written[.fileURL].flatMap { URL(string: String(decoding: $0, as: UTF8.self)) }
            return FakePasteboardItem(
                types: representations.map(\.type), bytes: written,
                onRead: { type in
                    state.withLock { $0.reads.append(type) }
                    guard type == .fileURL, let file else { return }
                    sandbox.read(fileURL: file, ofItem: index, at: fetchedAt)
                },
                standing: { writer.changeCount == fetchedAt })
        }
    }

    /// The grants ``sandbox`` counts.
    public var fileGrants: SandboxFileGrants { sandbox.fileGrants }

    /// The receiver ``setFilePromise(_:)`` placed last, or none.
    @MainActor public var filePromiseReceivers: [any FilePromiseReceiving] { promiseReceivers }

    @MainActor private var promiseReceivers: [any FilePromiseReceiving] = []

    /// Every type the user's own copy was read for — as data or as a string —
    /// in the order read, for a test proving what was read when.
    public var residentReads: [NSPasteboard.PasteboardType] { state.withLock { $0.reads } }

    // MARK: - Promised writes

    /// Every promised type across all items, concatenated in item order (a
    /// multi-file offer promises one item per file).
    public var promisedTypes: [NSPasteboard.PasteboardType] { writer.promisedTypes }

    /// The types each promised item offers, in item order.
    public var promisedTypesByItem: [[NSPasteboard.PasteboardType]] { writer.promisedTypesByItem }

    /// The data each written item holds now, in item order — what a write
    /// placed as real data rather than promised.
    public var dataByItem: [[NSPasteboard.PasteboardType: Data]] { writer.dataByItem }

    /// Fires a promised item's provider the way the OS does, synchronously.
    ///
    /// `itemIndex` targets one item, needed when several promise the same type
    /// (`.fileURL` across a multi-file offer); `nil` takes the first offering
    /// it. **This blocks until the pull behind the promise resolves**, so call
    /// it off the test's main actor.
    public func invokeProvider(
        forType type: NSPasteboard.PasteboardType, itemIndex: Int? = nil
    ) -> Data? {
        guard let bytes = writer.invokeProvider(forType: type, itemIndex: itemIndex) else {
            return nil
        }
        state.withLock { $0.resolved[type] = bytes }
        return bytes
    }

    /// Drops the resident copy and clears the write half.
    @discardableResult
    public func prepareForNewContents(with options: NSPasteboard.ContentsOptions) -> Int {
        clearResidents()
        return writer.prepareForNewContents(with: options)
    }

    /// Registers one lazy promise per item, recording no bytes.
    @discardableResult
    public func writeItems(_ items: [ClipboardWriteItem]) -> Bool {
        writer.writeItems(items)
        clearResidents()
        return true
    }

    /// The bytes item `index` of a write holds as `type` (``FakeWritePasteboard/data(forType:itemAt:)``).
    public func data(forType type: NSPasteboard.PasteboardType, itemAt index: Int) -> Data? {
        writer.data(forType: type, itemAt: index)
    }

    /// Empties the pasteboard, resident copy and promise alike.
    @discardableResult
    public func clearContents() -> Int {
        clearResidents()
        return writer.clearContents()
    }

    // MARK: - Resident setup (a user copying)

    /// Places resident (type, data) pairs, modelling a user copying in the
    /// guest. Clears any promise.
    @discardableResult
    public func setItem(_ representations: [(type: NSPasteboard.PasteboardType, data: Data)]) -> Bool {
        setItems([representations])
    }

    /// Places several resident pasteboard items, modelling a multi-select copy
    /// in the guest.
    @discardableResult
    public func setItems(_ items: [[(type: NSPasteboard.PasteboardType, data: Data)]]) -> Bool {
        state.withLock { state in
            state.residents = items.map { item in item.map { (type: $0.type, data: Optional($0.data)) } }
            state.resolved.removeAll()
        }
        writer.replaceFromAnotherProcess()
        return true
    }

    // MARK: - A copy in stages (docs/research/2026-12-09-pasteboard-copy-stages.md)

    /// Another process's copy takes the pasteboard, as `declareTypes(_:owner:)` and `clearContents()` begin: the
    /// change count moves, and the pasteboard holds no item until the copy declares one.
    public func takeFromAnotherProcess() {
        clearResidents()
        writer.replaceFromAnotherProcess()
    }

    /// The copy that took the pasteboard declares `types` on its first item, after any it declared already, as
    /// `addTypes(_:owner:)` and `setData(_:forType:)` do (`declareTypes(_:owner:)` clears the contents first),
    /// writing none of their bytes: each reads as nothing until ``writeDeclared(_:)``. The change count stays where
    /// the take moved it.
    public func declareFromAnotherProcess(_ types: [NSPasteboard.PasteboardType]) {
        state.withLock { state in
            let declared = types.map { (type: $0, data: Data?.none) }
            if state.residents.isEmpty { state.residents = [declared] } else { state.residents[0] += declared }
        }
        changed.notify()
    }

    /// The copy writes `bytes` for the types it declared: what each reads as changes, and nothing else a reader sees
    /// does — not the change count, the items or their types.
    public func writeDeclared(_ bytes: [NSPasteboard.PasteboardType: Data]) {
        state.withLock { state in
            state.residents = state.residents.map { item in
                item.map { (type: $0.type, data: bytes[$0.type] ?? $0.data) }
            }
        }
        changed.notify()
    }

    /// Places one item per URL, each its file URL alone — a Finder drag of
    /// those files.
    @discardableResult
    public func setFiles(_ urls: [URL]) -> Bool {
        setItems(urls.map { [(type: .fileURL, data: Data($0.absoluteString.utf8))] })
    }

    /// Places one item carrying a file promise and nothing else — a Photos
    /// drag's shape, which `NSFilePromiseReceiver` reads a receiver from.
    @discardableResult
    public func setFilePromise() -> Bool {
        setItem(NSFilePromiseReceiver.readableDraggedTypes.map { (type: .init($0), data: Data()) })
    }

    /// Places one item carrying `receiver`'s file promise and nothing else, `receiver` the receiver every later
    /// read of the pasteboard's promises yields.
    @MainActor
    @discardableResult
    public func setFilePromise(_ receiver: any FilePromiseReceiving) -> Bool {
        setFilePromise()
        promiseReceivers = [receiver]
        return true
    }

    /// Replaces the resident item with a single text representation —
    /// equivalent to a user copying text inside the guest.
    @discardableResult
    public func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
        setItem([(type: type, data: Data(string.utf8))])
    }

    private func clearResidents() {
        state.withLock { state in
            state.residents.removeAll()
            state.resolved.removeAll()
        }
    }
}

#if DEBUG
extension FakePasteboard: ClipboardTestPolledPasteboard {}
#endif
