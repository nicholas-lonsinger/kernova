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
        /// nil while a copy's file is still to be bookmarked; the item's `others` types beside it. `promise` is the
        /// item's file promise, held in its place when the file cannot be opened; with none, the `others` alone are
        /// held, the file left out.
        case file(URL, reach: ClipboardFileReach?, promise: (index: Int, file: PromisedFile)?, others: Others)
        /// A file promise: the index of its receiver, and its file, with the item's `others` types beside it.
        case promise(Int, PromisedFile, others: Others)
        /// The files a called-in promise lands.
        case landing([(landed: Task<URL, any Error>, file: PromisedFile)])
    }

    /// Pasteboard item `item`'s types that cross as data.
    private typealias Others = (item: Int, types: [String])

    /// A file a promise produces, as the promise declares it before it is called in.
    private struct PromisedFile: Sendable {
        let name: String
        let type: TypeDescriptor
        let isFolder: Bool
        let isImage: Bool

        /// The file, promised, its size unknown, served by `route`.
        func held(route: ClipboardRoute) -> ClipboardHeldFile {
            ClipboardHeldFile(
                name: name, type: type, kind: isFolder ? .folder(estimatedBytes: 0) : .file(bytes: 0),
                isImage: isImage, promised: true, route: route, contents: nil)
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
    ///   or this process cannot open or tell the type or size of, with no promise beside it, holds those other types
    ///   alone, the file lost.
    /// - `promises` are the receivers `readObjects(forClasses: [NSFilePromiseReceiver.self])` yields: one per item
    ///   that carries one (``carriesPromiseReceiver(_:)``), in order. Every such item takes the next, whether or not
    ///   it holds it. An item naming no file on disk, or one this process cannot open or tell the type or size of,
    ///   holds its receiver's file promised: it is called in only when served, into a directory `promiseDestination`
    ///   makes, and named as the promise names it so far, every other type of the item beside it but those naming a
    ///   file or the promise.
    /// - Any other item holds each of its types, its bytes read from the pasteboard when served, and only while the
    ///   pasteboard is unchanged. Marker and file-reference types are never held, nor a type carrying the URL of a
    ///   file the item names.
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
        promises: [any FilePromiseReceiving] = [],
        promiseDestination: @escaping @MainActor () throws -> URL = { throw ClipboardServeError.unavailable },
        sizeOf: (@Sendable (URL) -> Int)? = { LocalItem.estimatedByteCount(ofFolderAt: $0.path) }
    ) async -> (reading: ClipboardReading, fileAccess: PasteboardFileAccess?) {
        if let written = publisher.ledger.standingWrite(on: pasteboard) {
            guard written.publisher !== publisher else { return (.ownPublication, nil) }
            return (.holds(PasteboardHolding.relaying(written.publication, on: pasteboard)), nil)
        }
        let copy = await read(
            pasteboard, promises: promises, calledIn: [], rule: .clipboard, sizeOf: sizeOf,
            promiseDestination: promiseDestination)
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
        await read(pasteboard, promises: promises.map(\.receiver), calledIn: promises, rule: .drop, sizeOf: sizeOf) {
            throw ClipboardServeError.unavailable
        }.holding
    }

    /// Which pasteboard items a read holds, and how.
    private enum Rule {
        /// Every item: a file on disk, a promise when no file on disk is named, any other item's types.
        case clipboard
        /// Files, folders and promises only, a promise before a file on disk.
        case drop
    }

    private static func read(
        _ pasteboard: any ClipboardReadPasteboard, promises: [any FilePromiseReceiving],
        calledIn: [CalledInFilePromise], rule: Rule, sizeOf: (@Sendable (URL) -> Int)?,
        promiseDestination: @escaping @MainActor () throws -> URL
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
            var nextPromise = promises.startIndex
            for (index, item) in pasteboardItems.enumerated() {
                var receiver: Int?
                if carriesPromiseReceiver(item), nextPromise < promises.endIndex {
                    receiver = nextPromise
                    nextPromise += 1
                }
                if rule == .drop, let receiver {
                    let promise = calledIn[receiver]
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
                    let promise = receiver.map { ($0, promisedFile(promises[$0])) }
                    let reach: ClipboardFileReach? =
                        rule == .drop ? .granted(url) : access.bookmark(ofItem: index).map { .bookmarked($0) }
                    pending.append(.file(url, reach: reach, promise: promise, others: others))
                } else if case .notAFile = resolution, let receiver {
                    pending.append(.promise(receiver, promisedFile(promises[receiver]), others: others))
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
            origins: origins, readFrom: pasteboard, at: generation, servingFrom: pasteboard, promises: promises,
            promiseDestination: promiseDestination, fileAccess: fileAccess, fileGrants: grants)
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
            guard case .file(let url, nil, _, let others) = entry else { return nil }
            return (others.item, url)
        }
        guard !unmarked.isEmpty else { return pending }
        await access.bookmarking(unmarked).value
        return pending.map { entry in
            guard case .file(let url, nil, let promise, let others) = entry else { return entry }
            return .file(
                url, reach: access.bookmark(ofItem: others.item).map { .bookmarked($0) } ?? .granted(url),
                promise: promise, others: others)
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
        case .promise(let index, let file, let others):
            return promised(index, file, others: others, routes: &routes)
        case .landing(let files):
            let held = files.map { landing in
                landing.file.held(
                    route: routes.route(.landing(landing.landed, landing.file.isFolder ? .folder : .file)))
            }
            return .copied(flavors: [], files: held, lost: [])
        case .file(let url, let reach, let promise, let others):
            // Named as the user copied it, its bytes read from what it resolves to.
            let reached = reach.flatMap { $0.reached(through: grants) }
            defer { reached?.grant?.release() }
            guard let reached, let source = readableSource(for: reached.url),
                let facts = fileFacts(of: source, sizeOf: sizeOf)
            else {
                // A file this process cannot open, or tell the type or size of, is never held; the item's promise,
                // called in, writes one it can, and with none the rest of the item is held without it, the file lost.
                guard let promise else {
                    return .copied(
                        flavors: flavors(of: others, routes: &routes), files: [], lost: [url.lastPathComponent])
                }
                return promised(promise.index, promise.file, others: others, routes: &routes)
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
            case .folder:
                route = routes.route(.local(origin, .folder))
                contents = nil
            case .file:
                route = routes.route(.local(origin, .file))
                contents = routes.route(.local(origin, .inline))
            }
            let file = ClipboardHeldFile(
                name: url.lastPathComponent, type: facts.type, kind: facts.kind, isImage: facts.isImage,
                promised: false, route: route, contents: contents)
            return .copied(flavors: flavors(of: others, routes: &routes), files: [file], lost: [])
        }
    }

    /// What `source`, a file or folder this process can open, is: its type, whether it is an image's, and its kind,
    /// a folder's bytes estimated by `sizeOf`. Nil when it is a file whose type or size cannot be told.
    nonisolated private static func fileFacts(
        of source: URL, sizeOf: (@Sendable (URL) -> Int)?
    ) -> (type: TypeDescriptor, kind: ClipboardHeldFile.Kind, isImage: Bool)? {
        guard let values = try? source.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .fileSizeKey])
        else { return nil }
        let isImage = values.contentType?.conforms(to: .image) == true
        if values.isDirectory == true {
            let type = TypeDescriptor(appleUTI: values.contentType?.identifier ?? UTType.folder.identifier)
            return (type, .folder(estimatedBytes: sizeOf?(source) ?? 0), isImage)
        }
        guard let contentType = values.contentType, let size = values.fileSize else { return nil }
        return (TypeDescriptor(appleUTI: contentType.identifier), .file(bytes: size), isImage)
    }

    /// The file promise `index` as `file`, with pasteboard item `others.item`'s `others.types` beside it.
    nonisolated private static func promised(
        _ index: Int, _ file: PromisedFile, others: Others, routes: inout Routes
    ) -> ClipboardHeldItem {
        let held = file.held(route: routes.route(.promise(index, file.isFolder ? .folder : .file)))
        return .copied(flavors: flavors(of: others, routes: &routes), files: [held], lost: [])
    }

    /// Pasteboard item `others.item`'s `others.types`, none of them read.
    nonisolated private static func flavors(of others: Others, routes: inout Routes) -> [ClipboardHeldFlavor] {
        others.types.map { type in
            ClipboardHeldFlavor(
                type: TypeDescriptor(appleUTI: type), route: routes.route(.pasteboard(item: others.item, type: type)))
        }
    }

    /// A promise's first file, named by the first name it gives so far.
    private static func promisedFile(_ receiver: any FilePromiseReceiving) -> PromisedFile {
        promisedFile(receiver, file: 0, named: receiver.fileNames.first(where: { !$0.isEmpty }) ?? "")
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
