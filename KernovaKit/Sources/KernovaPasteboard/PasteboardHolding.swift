import AppKit
import Foundation
import KernovaClipboardItems
import KernovaFileTree
import KernovaKit
import KernovaSynchronization
import KernovaWire

/// What one read of a pasteboard holds, served by the routes its facts name: the Mac's
/// ``ClipboardHoldingSource``, built by ``ClipboardPasteboardReader``. No byte is read, and no file a copy names is
/// reached, until ``serve(_:byteCeiling:)``.
@MainActor
final class PasteboardHolding: ClipboardHoldingSource {
    /// Where the bytes a route names come from.
    enum Origin: Sendable {
        /// A type of a pasteboard item, read while the pasteboard still holds what was read.
        case pasteboard(item: Int, type: String)
        /// The file or folder a copy's pasteboard item `item` names by its `public.file-url`, reached only when
        /// served, where that URL names it then.
        case copiedFile(item: Int)
        /// A dropped regular file, at the URL the drop's read named, under the grant that read took.
        case file(URL)
        /// A dropped directory, as ``file(_:)`` reaches one.
        case folder(URL)
        /// A file a promise called in before the pasteboard was read lands, served as `storage` names it.
        case landing(Task<URL, any Error>, Representation.Storage)
        /// Another connection's representation, which a write of this process holds only as that connection's
        /// promise: pulled through `puller` when served, for as long as that offer lasts.
        case upstream(any ClipboardItemPulling, item: Int, representation: Int, Representation.Storage)
    }

    /// The access every read of the generation read shares: the grants its reads of file URLs took, held while the
    /// holding lives. A copy's always has one; nil for a relayed write's, and for a drop's whose reads took no grant.
    let fileAccess: PasteboardFileAccess?

    private let origins: [Origin]
    /// The pasteboard ``Origin/pasteboard(item:type:)`` reads, nil when the holding reads none of it.
    private let pasteboard: (any ClipboardReadPasteboard)?
    /// The pasteboard's items as the read fetched them, through which a copied file's URL is read.
    private let items: [any ClipboardPasteboardItemReading]
    /// The pasteboard the holding was read from, and its generation then, whether or not it serves from it.
    private let readFrom: (pasteboard: any ClipboardReadPasteboard, generation: ClipboardGeneration)
    /// Watches the pasteboard the holding was read from while anything waits for it to move on.
    private var movedOnWatch: ClipboardPasteboardWatch.Observation?
    /// Hear the pasteboard the holding was read from move on from it (``whenMovedOn(_:)``).
    private var onMovedOn: [@MainActor () -> Void] = []

    init(
        origins: [Origin], readFrom pasteboard: any ClipboardReadPasteboard, at generation: ClipboardGeneration,
        servingFrom served: (any ClipboardReadPasteboard)?, items: [any ClipboardPasteboardItemReading] = [],
        fileAccess: PasteboardFileAccess? = nil
    ) {
        self.origins = origins
        self.fileAccess = fileAccess
        self.pasteboard = served
        self.items = items
        readFrom = (pasteboard, generation)
    }

    /// Whether the pasteboard this holding was read from still holds what it was read from: its generation has not
    /// moved since. The one answer to whether it moved on, for its watch and its serves alike.
    private var standsOnItsPasteboard: Bool {
        readFrom.pasteboard.generation == readFrom.generation
    }

    /// Runs `handler` once, at the first poll of the pasteboard this holding was read from to find it no longer
    /// holds what it was read from (``standsOnItsPasteboard``) — in the watch's
    /// ``ClipboardPasteboardWatch/Turn/standingWrites`` turn, so before any read that poll starts — or at
    /// once when it already does not. The holding watches that pasteboard only while it lives and something waits.
    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        guard standsOnItsPasteboard else { return handler() }
        onMovedOn.append(handler)
        guard movedOnWatch == nil else { return }
        movedOnWatch = ClipboardPasteboardWatch.observe(readFrom.pasteboard, in: .standingWrites) { [weak self] in
            guard let self, !self.standsOnItsPasteboard else { return }
            self.movedOnWatch?.cancel()
            self.movedOnWatch = nil
            let handlers = self.onMovedOn
            self.onMovedOn = []
            for handler in handlers { handler() }
        }
    }

    /// What a write of another publisher of this process holds, built from what it was made from: the pasteboard
    /// holding it is never read, since each read of a promise fires its provider in this process. Every flavor the
    /// write placed is a representation of the far side's offer, promised and pulled through its puller when served
    /// (``Origin/upstream``), for as long as that offer lasts. `pasteboard` holds the write now.
    static func relaying(
        _ publication: ClipboardPublication, on pasteboard: any ClipboardReadPasteboard
    ) -> ClipboardHolding {
        var origins: [Origin] = []
        var items: [ClipboardHeldItem] = []
        for item in publication.items {
            var relayed: [ClipboardHeldRepresentation] = []
            for flavor in item.flavors {
                var representation = item.offered.representations[flavor.representation]
                representation.promised = true
                relayed.append(ClipboardHeldRepresentation(representation, route: ClipboardRoute(origins.count)))
                origins.append(
                    .upstream(
                        publication.puller, item: item.index, representation: flavor.representation,
                        representation.storage))
            }
            items.append(.relayed(relayed))
        }
        let holding = PasteboardHolding(
            origins: origins, readFrom: pasteboard, at: pasteboard.generation, servingFrom: nil)
        let glance = ClipboardGlance(isEmpty: false, marks: ClipboardMarks(concealed: publication.concealed))
        return ClipboardHolding(glance: glance, items: items, source: holding)
    }

    /// Serves what `route` names, reading its bytes now.
    ///
    /// A pasteboard type is read only while the pasteboard still holds what was read, and its bytes, or their absence,
    /// count only if it still does once they are read: its change count only grows, so they are then the copy's. A
    /// pasteboard that moved on ends the serve as that move (``ClipboardServeError/movedOn``). A declared type that
    /// yields no bytes while the copy stands, as while the app copying it is still writing them
    /// (docs/research/2026-12-09-pasteboard-copy-stages.md), is a read that failed. A copied file or folder is reached
    /// as ``servedCopiedFile(_:)`` says. A drop's promise was called in, inside its drag, before its pasteboard was
    /// read, and every serve of a promised file serves what its call-in wrote, waiting for it as long as its source
    /// takes, or until the task serving it is cancelled. A FILE or FOLDER is read by the item source serving the pull, under the
    /// access served beside it, which holds the grants the reads of the generation's file URLs took until the serve
    /// ends. What another connection promised is pulled through that connection's puller now. Each is read whole, and
    /// the pull's container holds it to its ceiling.
    func serve(_ route: ClipboardRoute, byteCeiling _: UInt64) async throws(ClipboardServeError) -> ClipboardServed {
        guard origins.indices.contains(route.number) else { throw .unavailable }
        switch origins[route.number] {
        case .pasteboard(let index, let type):
            guard let pasteboard else { throw .unavailable }
            guard standsOnItsPasteboard else { throw .movedOn }
            let pasteboardItems = pasteboard.items
            let data =
                pasteboardItems.indices.contains(index)
                ? pasteboardItems[index].data(forType: NSPasteboard.PasteboardType(type)) : nil
            guard standsOnItsPasteboard else { throw .movedOn }
            // The item count is part of the generation, so a pasteboard that stands still holds item `index`.
            guard let data else { throw .readFailed }
            return ClipboardServed(.bytes(data))
        case .copiedFile(let index):
            return try await servedCopiedFile(index)
        case .file(let url):
            return try await served(url, as: .file)
        case .folder(let url):
            return try await served(url, as: .folder)
        case .landing(let file, let storage):
            return ClipboardServed(try await Self.served(landing: file, as: storage))
        case .upstream(let puller, let upstreamItem, let upstreamRepresentation, .inline):
            let bytes = await withCheckedContinuation { continuation in
                puller.pullBytes(item: upstreamItem, representation: upstreamRepresentation) {
                    continuation.resume(returning: $0)
                }
            }
            guard let bytes else { throw .unavailable }
            return ClipboardServed(.bytes(bytes))
        case .upstream(let puller, let upstreamItem, let upstreamRepresentation, let storage):
            let landed = await withCheckedContinuation { continuation in
                puller.pullFile(item: upstreamItem, representation: upstreamRepresentation) {
                    continuation.resume(returning: $0)
                }
            }
            guard let landed else { throw .unavailable }
            return ClipboardServed(try Self.served(landed, as: storage))
        }
    }

    /// The file or folder pasteboard item `index` names, while the pasteboard still holds the copy that was read:
    /// where the item's `public.file-url` names it now, read from what it resolves to under the access that holds the
    /// grant the generation's first read of that URL took, and named as
    /// ``PathComponent/item(named:untitledExtension:)`` names it. The URL is read on the main actor between two
    /// checks of the pasteboard, and every call on the file — opening it included, a call macOS may hold behind a
    /// prompt — is made off it. A file this process cannot open, or an item naming none, is a read that failed; the
    /// item's other types serve on.
    ///
    /// The URL is read through the item as the copy's read fetched it, retained from the copy to the serve. AppKit
    /// advises against that ([`NSPasteboardItem`](https://developer.apple.com/documentation/appkit/nspasteboarditem):
    /// "Use pasteboard items during a single pasteboard interaction, rather than retaining and reusing them. A
    /// pasteboard item is only valid until the owner of the pasteboard changes.") and documents what a retained item
    /// does once the pasteboard moves on: "When a pasteboard item’s owner changes, it becomes stale and its methods
    /// return an empty array, nil, or false." A read that races the move so reads nothing of what replaced the copy,
    /// and takes no grant of another copy's file (2026-11-18 pasteboard-file-grants note, observation 13).
    private func servedCopiedFile(_ index: Int) async throws(ClipboardServeError) -> ClipboardServed {
        guard let fileAccess, items.indices.contains(index) else { throw .unavailable }
        guard standsOnItsPasteboard else { throw .movedOn }
        let string = fileAccess.fileURL(ofItem: index, items[index])
        guard standsOnItsPasteboard else { throw .movedOn }
        guard let string, let url = URL(string: string), url.isFileURL else { throw .readFailed }
        fileAccess.keepWhileStanding()
        let found = await Task.detached { () -> ClipboardServedRepresentation? in
            guard let source = ClipboardPasteboardReader.readableSource(for: url) else { return nil }
            return try? Self.served(source, as: .fileOrFolder, named: url.lastPathComponent)
        }.value
        guard let found else { throw .readFailed }
        return ClipboardServed(found, access: fileAccess.retained())
    }

    /// The dropped file or folder at `url`, served as `storage` names it, off the main actor, under the access the
    /// drop's read took.
    private func served(_ url: URL, as storage: Representation.Storage) async throws(ClipboardServeError)
        -> ClipboardServed
    {
        let served = try await Task.detached { () -> Result<ClipboardServedRepresentation, ClipboardServeError> in
            Result { () throws(ClipboardServeError) in try Self.served(url, as: storage) }
        }.value.get()
        return ClipboardServed(served, access: fileAccess?.retained())
    }

    /// The file `landing` lands, once it has, served as `storage` names it: `.readFailed` once the calling task
    /// is cancelled first, which leaves the call-in running for any later serve.
    private static func served(landing: Task<URL, any Error>, as storage: Representation.Storage)
        async throws(ClipboardServeError) -> ClipboardServedRepresentation
    {
        let landed: URL
        do {
            landed = try await value(of: landing)
        } catch {
            throw .readFailed
        }
        return try served(landed, as: storage)
    }

    /// `task`'s value, or `CancellationError` as soon as the calling task is cancelled, `task` running on.
    nonisolated private static func value<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
        let waiter = Locked<(continuation: CheckedContinuation<Value, any Error>?, cancelled: Bool)>((nil, false))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = waiter.withLock { waiter -> Bool in
                    if !waiter.cancelled { waiter.continuation = continuation }
                    return waiter.cancelled
                }
                guard !cancelled else { return continuation.resume(throwing: CancellationError()) }
                Task {
                    let result = await task.result
                    waiter.withLock { waiter in
                        defer { waiter.continuation = nil }
                        return waiter.continuation
                    }?.resume(with: result)
                }
            }
        } onCancel: {
            waiter.withLock { waiter in
                waiter.cancelled = true
                defer { waiter.continuation = nil }
                return waiter.continuation
            }?.resume(throwing: CancellationError())
        }
    }

    /// `url` served as `storage` names it, a FILE_OR_FOLDER under `name` — `url`'s own last component when nil — as
    /// ``PathComponent/item(named:untitledExtension:)`` names an item of its content type, or why it cannot be.
    nonisolated private static func served(
        _ url: URL, as storage: Representation.Storage, named name: String? = nil
    ) throws(ClipboardServeError) -> ClipboardServedRepresentation {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentTypeKey])
        else { throw .unavailable }
        switch storage {
        case .file where values.isRegularFile == true: return .file(url)
        case .folder where values.isDirectory == true: return .folder(url)
        case .fileOrFolder where values.isRegularFile == true || values.isDirectory == true:
            let type = values.contentType.map { TypeDescriptor(appleUTI: $0.identifier) }
            let untitled = type.flatMap(PasteboardTypeVocabulary().filenameExtension(for:))
            return .item(url, name: .item(named: name ?? url.lastPathComponent, untitledExtension: untitled))
        default: throw .readFailed
        }
    }
}
