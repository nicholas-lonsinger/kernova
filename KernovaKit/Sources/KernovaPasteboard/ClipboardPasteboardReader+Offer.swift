import AppKit
import Foundation
import KernovaClipboardItems
import KernovaFileTree
import KernovaKit
import KernovaWire
import UniformTypeIdentifiers

extension ClipboardPasteboardReader {
    /// One pasteboard item, classified on the main actor.
    private enum PendingItem: Sendable {
        /// Inline types of pasteboard item `item`, none of them read; `fileLeftOut` names the file the item named
        /// that is gone.
        case inline(item: Int, types: [String], fileLeftOut: String?)
        /// A file or folder on disk, named by the URL pasteboard item `others.item` names and reached by `reach`,
        /// nil while a copy's file is still to be bookmarked; the item's `others` types beside it, held alone when
        /// the file cannot be opened.
        case file(URL, reach: ClipboardFileReach?, others: Others)
        /// The files a called-in promise lands.
        case landing([(landed: Task<URL, any Error>, file: PromisedFile)])
    }

    /// Pasteboard item `item`'s types that cross as data.
    private typealias Others = (item: Int, types: [String])

    /// A file a called-in promise lands, as the promise declares it.
    private struct PromisedFile: Sendable {
        let name: String
        let type: TypeDescriptor
        let isFolder: Bool
        let isImage: Bool

        /// The file, promised, nothing of it known, served by `route`.
        func held(route: ClipboardRoute) -> ClipboardHeldFile {
            ClipboardHeldFile(
                name: name, type: type, kind: .promised(isFolder: isFolder), isImage: isImage, route: route,
                contents: nil)
        }
    }

    /// The origins a read's facts route to, numbered as it assigns them.
    private struct Routes {
        var origins: [PasteboardHolding.Origin] = []

        mutating func route(_ origin: PasteboardHolding.Origin) -> ClipboardRoute {
            origins.append(origin)
            return ClipboardRoute(origins.count - 1)
        }
    }

    /// What `pasteboard` holds as a copy, one held item per pasteboard item, reading no content.
    ///
    /// - An item naming a file on disk holds it, named as it was copied by, and every other type of the item beside
    ///   it but those naming the file, which the far side rebuilds from the file it lands. An item whose file is gone,
    ///   or this process cannot open or tell the type or size of, holds those other types alone, the file lost.
    /// - Any other item holds each of its types, its bytes read from the pasteboard when served, and only while the
    ///   pasteboard is unchanged. Marker and file-reference types are never held, nor a type carrying the URL of a
    ///   file the item names.
    ///
    /// A file promise is never held: AppKit lets one be called in only during a drag's callbacks
    /// (docs/research/2026-12-09-pasteboard-copy-stages.md), so an item naming a file only through its promise holds
    /// its other types and no file.
    ///
    /// The pasteboard's markers are its marks; a glance at it that may offer nothing ends the read
    /// (``ClipboardGlance/mayOfferSomething``). Stat-ing the files, and `sizeOf`'s folder estimate, run off the main
    /// actor and download no dataless file (``readableSource(for:opening:)``).
    ///
    /// A pasteboard holding a promised write of this process, as `publisher`'s ledger records it, is never read: each
    /// promise would fire its provider in this process. `publisher`'s own write is ``ClipboardReading/ownPublication``;
    /// another publisher's is held as it was published (``PasteboardHolding/relaying(_:on:)``).
    ///
    /// `fileAccess` is the access holding the grants the read took of the generation it read, which the holding holds
    /// too; nil when it holds none.
    static func readCopy(
        from pasteboard: any ClipboardReadPasteboard,
        publisher: ClipboardPasteboardPublisher,
        sizeOf: (@Sendable (URL) -> Int)? = { LocalItem.estimatedByteCount(ofFolderAt: $0.path) }
    ) async -> (reading: ClipboardReading, fileAccess: PasteboardFileAccess?) {
        if let written = publisher.ledger.standingWrite(on: pasteboard) {
            guard written.publisher !== publisher else { return (.ownPublication, nil) }
            return (.holds(PasteboardHolding.relaying(written.publication, on: pasteboard)), nil)
        }
        let copy = await read(pasteboard, calledIn: [], rule: .clipboard, sizeOf: sizeOf)
        return (.holds(copy.holding), copy.fileAccess)
    }

    /// What a drop of `pasteboard` holds: each pasteboard item the files and folders it names on disk, or the files
    /// its file promise names, reading no content.
    ///
    /// `promises` are the drop's promises, called in already (``CalledInFilePromise/callIn(_:into:operationQueue:)``),
    /// so each file is named as its source named it once called in. An item carrying a promise holds it even beside a
    /// file URL: the promise is what the source means to hand over, where a Photos asset's URL names the library's
    /// smaller derivative of it. An item that is neither holds nothing.
    public static func readDrop(
        from pasteboard: any ClipboardReadPasteboard, promises: [CalledInFilePromise],
        sizeOf: (@Sendable (URL) -> Int)? = { LocalItem.estimatedByteCount(ofFolderAt: $0.path) }
    ) async -> ClipboardHolding {
        await read(pasteboard, calledIn: promises, rule: .drop, sizeOf: sizeOf).holding
    }

    /// Which pasteboard items a read holds, and how.
    private enum Rule {
        /// Every item: a file on disk, any other item's types.
        case clipboard
        /// Files, folders and promises only, a promise before a file on disk.
        case drop
    }

    /// `calledIn` are a drop's promises, one per item that carries one (``carriesPromiseReceiver(_:)``), in order.
    private static func read(
        _ pasteboard: any ClipboardReadPasteboard, calledIn: [CalledInFilePromise], rule: Rule,
        sizeOf: (@Sendable (URL) -> Int)?
    ) async -> (holding: ClipboardHolding, fileAccess: PasteboardFileAccess?) {
        // Before the items, so a copy landing meanwhile leaves the holding moved on from at once.
        let generation = pasteboard.generation
        let pasteboardItems = pasteboard.items
        let changeCount = pasteboard.changeCount
        let grants = pasteboard.fileGrants
        let glance = ClipboardSnapshotPolicy.glance(of: pasteboardItems)
        guard glance.mayOfferSomething else {
            let nothing = PasteboardHolding(
                origins: [], readFrom: pasteboard, at: generation, servingFrom: pasteboard, fileGrants: grants)
            return (ClipboardHolding(glance: glance, items: [], source: nothing), nil)
        }

        var pending: [PendingItem] = []
        var fileAccess: PasteboardFileAccess?
        // The read's access to the generation's files, let go at this block's end unless the holding holds it.
        do {
            let access = PasteboardFileAccess.reading(pasteboard, at: changeCount)
            var promises = calledIn.makeIterator()
            for (index, item) in pasteboardItems.enumerated() {
                if rule == .drop, carriesPromiseReceiver(item), let promise = promises.next() {
                    pending.append(
                        .landing(
                            promise.files.enumerated().map { index, file in
                                (file.landed, promisedFile(promise.receiver, file: index, named: file.name))
                            }))
                    continue
                }
                let resolution = fileURLResolution(in: item) { access.fileURL(ofItem: index, item) }
                let others = (item: index, types: rule == .clipboard ? inlineTypes(of: item.types.map(\.rawValue)) : [])
                if case .resolved(let url) = resolution {
                    let reach: ClipboardFileReach? =
                        rule == .drop ? .granted(url) : access.bookmark(ofItem: index).map { .bookmarked($0) }
                    pending.append(.file(url, reach: reach, others: others))
                } else if case .vanished(let url) = resolution {
                    pending.append(.inline(item: index, types: others.types, fileLeftOut: url.lastPathComponent))
                } else {
                    pending.append(.inline(item: index, types: others.types, fileLeftOut: nil))
                }
            }

            if rule == .clipboard { pending = await bookmarkingFiles(of: pending, in: access) }
            fileAccess = access.holdsGrants ? access : nil
        }
        let (items, origins) = await Task.detached {
            DatalessMaterialization.off.during {
                var routes = Routes()
                let items = pending.map { resolve($0, grants: grants, sizeOf: sizeOf, routes: &routes) }
                return (items, routes.origins)
            }
        }.value
        let holding = PasteboardHolding(
            origins: origins, readFrom: pasteboard, at: generation, servingFrom: pasteboard, fileAccess: fileAccess,
            fileGrants: grants)
        return (ClipboardHolding(glance: glance, items: items, source: holding), fileAccess)
    }

    /// The types of an item, of `types`, held INLINE: every type but a marker, a file reference — a file promise's own
    /// types among them (``PasteboardTypeIdentity/isFileReference``) — and, when the item names a file or promises
    /// one, a type AppKit reads a URL from, in any spelling. Its plain text crosses as data: Finder's holds the file's
    /// name, not its path (macOS 27.2, host and guest, 2026-11-04).
    private static func inlineTypes(of types: [String]) -> [String] {
        let isFileItem = types.contains(where: ClipboardSnapshotPolicy.isFileReference(uti:))
        return types.filter {
            !ClipboardSnapshotPolicy.shouldSkipBeforeReading(uti: $0)
                && !(isFileItem && PasteboardTypeIdentity($0).carriesURL)
        }
    }

    /// `pending`, each copied file reached by the bookmark the generation's reads made of it, once one is, or else
    /// by its path, under the grant `access` keeps for it.
    private static func bookmarkingFiles(of pending: [PendingItem], in access: PasteboardFileAccess) async
        -> [PendingItem]
    {
        let unmarked = pending.compactMap { entry -> (item: Int, url: URL)? in
            guard case .file(let url, nil, let others) = entry else { return nil }
            return (others.item, url)
        }
        guard !unmarked.isEmpty else { return pending }
        await access.bookmarking(unmarked).value
        return pending.map { entry in
            guard case .file(let url, nil, let others) = entry else { return entry }
            return .file(
                url, reach: access.bookmark(ofItem: others.item).map { .bookmarked($0) } ?? .granted(url),
                others: others)
        }
    }

    /// What `pending` holds, its facts routed by `routes`; a file bookmarked is looked at under a grant `grants`
    /// starts for it and gives back at once.
    nonisolated private static func resolve(
        _ pending: PendingItem, grants: SandboxFileGrants, sizeOf: (@Sendable (URL) -> Int)?, routes: inout Routes
    ) -> ClipboardHeldItem {
        switch pending {
        case .inline(let index, let types, let fileLeftOut):
            return .copied(
                flavors: flavors(of: (index, types), routes: &routes), files: [], lost: fileLeftOut.map { [$0] } ?? [])
        case .landing(let files):
            let held = files.map { landing in
                landing.file.held(
                    route: routes.route(.landing(landing.landed, landing.file.isFolder ? .folder : .file)))
            }
            return .copied(flavors: [], files: held, lost: [])
        case .file(let url, let reach, let others):
            // Named as the user copied it, its bytes read from what it resolves to.
            let reached = reach.flatMap { $0.reached(through: grants) }
            defer { reached?.grant?.release() }
            guard let reached, let source = readableSource(for: reached.url),
                let facts = fileFacts(of: source, sizeOf: sizeOf)
            else {
                // A file this process cannot open, or tell the type or size of, is never held: the rest of the item
                // is held without it, the file lost.
                return .copied(
                    flavors: flavors(of: others, routes: &routes), files: [], lost: [url.lastPathComponent])
            }
            // A grant the holding holds reaches the file as read; a bookmark reaches it wherever it is when served.
            let origin: ClipboardFileReach
            if case .bookmarked(let bookmark)? = reach {
                origin = .bookmarked(bookmark)
            } else {
                origin = .granted(source)
            }
            let route: ClipboardRoute
            let contents: ClipboardRoute?
            switch facts.kind {
            case .folder, .promised:
                route = routes.route(.local(origin, .folder))
                contents = nil
            case .file:
                route = routes.route(.local(origin, .file))
                contents = routes.route(.local(origin, .inline))
            }
            let file = ClipboardHeldFile(
                name: url.lastPathComponent, type: facts.type, kind: facts.kind, isImage: facts.isImage, route: route,
                contents: contents)
            return .copied(flavors: flavors(of: others, routes: &routes), files: [file], lost: [])
        }
    }

    /// What `source`, a file or folder this process can open, is: its type, whether it is an image's, and its kind,
    /// its entry stated from the status a pull of it reads (``ClipboardHeldFile/Kind/onVolume(_:estimatingFolder:)``)
    /// and a folder's bytes estimated by `sizeOf`. Nil when it is neither a file nor a folder, or a file whose type or
    /// status cannot be told.
    nonisolated private static func fileFacts(
        of source: URL, sizeOf: (@Sendable (URL) -> Int)?
    ) -> (type: TypeDescriptor, kind: ClipboardHeldFile.Kind, isImage: Bool)? {
        guard let values = try? source.resourceValues(forKeys: [.contentTypeKey]),
            let status = try? POSIXTreeFileSystem().status(of: Array(source.path.utf8), in: treeRootDirectory),
            let kind = ClipboardHeldFile.Kind.onVolume(status, estimatingFolder: { sizeOf?(source) ?? 0 })
        else { return nil }
        let isImage = values.contentType?.conforms(to: .image) == true
        if status.kind == .directory {
            return (TypeDescriptor(appleUTI: values.contentType?.identifier ?? UTType.folder.identifier), kind, isImage)
        }
        guard let contentType = values.contentType else { return nil }
        return (TypeDescriptor(appleUTI: contentType.identifier), kind, isImage)
    }

    /// Pasteboard item `others.item`'s `others.types`, none of them read.
    nonisolated private static func flavors(of others: Others, routes: inout Routes) -> [ClipboardHeldFlavor] {
        others.types.map { type in
            ClipboardHeldFlavor(
                type: TypeDescriptor(appleUTI: type), route: routes.route(.pasteboard(item: others.item, type: type)))
        }
    }

    /// A promise's file `index`, named `name`: a folder when the file type the promise declares for it — its first
    /// when it declares fewer — is a directory, a file otherwise.
    private static func promisedFile(
        _ receiver: any FilePromiseReceiving, file index: Int, named name: String
    ) -> PromisedFile {
        let types = receiver.fileTypes
        let contentType = (types.indices.contains(index) ? types[index] : types.first).flatMap { UTType($0) }
        let isFolder = contentType?.conforms(to: .directory) == true
        let fallbackType: UTType = isFolder ? .folder : .data
        return PromisedFile(
            name: name, type: TypeDescriptor(appleUTI: (contentType ?? fallbackType).identifier), isFolder: isFolder,
            isImage: contentType?.conforms(to: .image) == true)
    }
}
