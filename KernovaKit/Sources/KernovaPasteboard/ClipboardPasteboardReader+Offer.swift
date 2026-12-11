import AppKit
import Foundation
import KernovaClipboardItems
import KernovaFileTree
import KernovaKit
import KernovaWire
import UniformTypeIdentifiers

extension ClipboardPasteboardReader {
    /// The origins a read's facts route to, numbered as it assigns them.
    private struct Routes {
        var origins: [PasteboardHolding.Origin] = []

        mutating func route(_ origin: PasteboardHolding.Origin) -> ClipboardRoute {
            origins.append(origin)
            return ClipboardRoute(origins.count - 1)
        }
    }

    /// What `pasteboard` holds as a copy, one held item per pasteboard item, read from what each item declares and
    /// nothing else: no type's bytes, and nothing of a file the copy names.
    ///
    /// - An item that names a file — by its `public.file-url`, a `promised-file-url`, or a file promise
    ///   (``carriesPromiseReceiver(_:)``) — holds that file or folder, told only when served
    ///   (``PasteboardHolding/Origin/copiedFile(item:promise:)``), and every other type of the item beside it but
    ///   those naming a file or carrying its URL, which the far side rebuilds from the file it lands.
    /// - Any other item holds each of its types.
    ///
    /// Each held type's bytes are read from the pasteboard when served, and only while the pasteboard is unchanged.
    /// Marker and file-reference types are never held. The pasteboard's markers are its marks; a glance at it that may
    /// offer nothing ends the read (``ClipboardGlance/mayOfferSomething``).
    ///
    /// A pasteboard holding a promised write of this process, as `publisher`'s ledger records it, is never read: each
    /// promise would fire its provider in this process. `publisher`'s own write is ``ClipboardReading/ownPublication``;
    /// another publisher's is held as it was published (``PasteboardHolding/relaying(_:on:)``).
    ///
    /// A promise the copy holds is called in when its file is first served, into a directory `promiseDestination`
    /// makes.
    static func readCopy(
        from pasteboard: any ClipboardReadPasteboard, publisher: ClipboardPasteboardPublisher,
        promiseDestination: @escaping @MainActor () throws -> URL = { throw ClipboardServeError.unavailable }
    ) -> ClipboardReading {
        if let written = publisher.ledger.standingWrite(on: pasteboard) {
            guard written.publisher !== publisher else { return .ownPublication }
            return .holds(PasteboardHolding.relaying(written.publication, on: pasteboard))
        }
        // Before the items, so a copy landing meanwhile leaves the holding moved on from at once.
        let generation = pasteboard.generation
        let changeCount = pasteboard.changeCount
        let pasteboardItems = pasteboard.items
        let glance = ClipboardSnapshotPolicy.glance(of: pasteboardItems)
        var routes = Routes()
        var items: [ClipboardHeldItem] = []
        if glance.mayOfferSomething {
            var nextPromise = 0
            for (index, item) in pasteboardItems.enumerated() {
                let types = item.types
                var promise: Int?
                if carriesPromiseReceiver(item) {
                    promise = nextPromise
                    nextPromise += 1
                }
                let flavors = inlineTypes(of: types.map(\.rawValue)).map { type in
                    ClipboardHeldFlavor(
                        type: TypeDescriptor(appleUTI: type), route: routes.route(.pasteboard(item: index, type: type)))
                }
                guard promise != nil || types.contains(where: fileURLTypes.contains) else {
                    items.append(.copied(flavors: flavors, files: []))
                    continue
                }
                let file = ClipboardHeldFile(
                    .toldWhenServed, promised: true, route: routes.route(.copiedFile(item: index, promise: promise)))
                items.append(.copied(flavors: flavors, files: [file]))
            }
        }
        let holding = PasteboardHolding(
            origins: routes.origins, readFrom: pasteboard, at: generation, servingFrom: pasteboard,
            items: pasteboardItems, promiseDestination: promiseDestination,
            fileAccess: PasteboardFileAccess.reading(pasteboard, at: changeCount))
        return .holds(ClipboardHolding(glance: glance, items: items, source: holding))
    }

    /// What a drop of `pasteboard` holds — each pasteboard item the file or folder it names on disk, or the files
    /// its file promise names, reading no content — and the name of each file it names that is gone, or that this
    /// process cannot open or tell the type or size of, which it leaves out.
    ///
    /// `promises` are the drop's promises, called in already (``CalledInFilePromise/callIn(_:into:operationQueue:)``),
    /// so each file is named as its source named it once called in. An item carrying a promise holds it even beside a
    /// file URL: the promise is what the source means to hand over, where a Photos asset's URL names the library's
    /// smaller derivative of it. An item that is neither holds nothing. Stat-ing the files, and `sizeOf`'s folder
    /// estimate, run off the main actor and download no dataless file (``readableSource(for:opening:)``); the drop's
    /// holding keeps the grants reading their file URLs took.
    public static func readDrop(
        from pasteboard: any ClipboardReadPasteboard, promises: [CalledInFilePromise],
        sizeOf: (@Sendable (URL) -> Int)? = { ClipboardDirectory.estimatedByteCount(at: $0) }
    ) async -> (holding: ClipboardHolding, lost: [String]) {
        let generation = pasteboard.generation
        let changeCount = pasteboard.changeCount
        let pasteboardItems = pasteboard.items
        let glance = ClipboardSnapshotPolicy.glance(of: pasteboardItems)
        guard glance.mayOfferSomething else {
            let nothing = PasteboardHolding(origins: [], readFrom: pasteboard, at: generation, servingFrom: pasteboard)
            return (ClipboardHolding(glance: glance, items: [], source: nothing), [])
        }
        let access = PasteboardFileAccess.reading(pasteboard, at: changeCount)
        var dropped: [Dropped] = []
        var lost: [String] = []
        var nextPromise = promises.startIndex
        for (index, item) in pasteboardItems.enumerated() {
            if carriesPromiseReceiver(item), nextPromise < promises.endIndex {
                let promise = promises[nextPromise]
                nextPromise += 1
                dropped.append(
                    .landing(
                        promise.files.enumerated().map { file, called in
                            (called.landed, promisedFile(promise.receiver, file: file, named: called.name))
                        }))
                continue
            }
            switch fileURLResolution(in: item, readingFileURL: { access.fileURL(ofItem: index, item) }) {
            case .resolved(let url): dropped.append(.file(url))
            case .vanished(let url): lost.append(url.lastPathComponent)
            case .notAFile: break
            }
        }
        let files = dropped.compactMap { if case .file(let url) = $0 { url } else { nil } }
        // Each file's source and facts, or nil for one this process cannot open or tell the type or size of.
        let described = await Task.detached {
            DatalessMaterialization.off.during {
                files.map { url -> (source: URL, type: TypeDescriptor, kind: ClipboardHeldFile.Kind)? in
                    // Named as the user dropped it, its bytes read from what it resolves to.
                    guard let source = readableSource(for: url), let facts = fileFacts(of: source, sizeOf: sizeOf)
                    else { return nil }
                    return (source, facts.type, facts.kind)
                }
            }
        }.value
        var routes = Routes()
        var items: [ClipboardHeldItem] = []
        var nextFile = described.startIndex
        for entry in dropped {
            switch entry {
            case .landing(let landing):
                let held = landing.map { landing in
                    ClipboardHeldFile(
                        .known(
                            name: landing.file.name, type: landing.file.type,
                            kind: landing.file.isFolder ? .folder(estimatedBytes: 0) : .file(bytes: 0)),
                        promised: true,
                        route: routes.route(.landing(landing.landed, landing.file.isFolder ? .folder : .file)))
                }
                items.append(.copied(flavors: [], files: held))
            case .file(let url):
                let facts = described[nextFile]
                nextFile += 1
                guard let facts else {
                    lost.append(url.lastPathComponent)
                    continue
                }
                let origin: PasteboardHolding.Origin
                switch facts.kind {
                case .file: origin = .file(facts.source)
                case .folder: origin = .folder(facts.source)
                }
                let held = ClipboardHeldFile(
                    .known(name: url.lastPathComponent, type: facts.type, kind: facts.kind), promised: false,
                    route: routes.route(origin))
                items.append(.copied(flavors: [], files: [held]))
            }
        }
        let holding = PasteboardHolding(
            origins: routes.origins, readFrom: pasteboard, at: generation, servingFrom: pasteboard,
            fileAccess: access.holdsGrants ? access : nil)
        return (ClipboardHolding(glance: glance, items: items, source: holding), lost)
    }

    /// What one item of a drop holds.
    private enum Dropped {
        /// The files a called-in promise lands.
        case landing([(landed: Task<URL, any Error>, file: PromisedFile)])
        /// A file or folder on disk, named by this URL.
        case file(URL)
    }

    /// The types naming the file an item holds, read for it only when that file is served.
    static let fileURLTypes: Set<NSPasteboard.PasteboardType> = [
        .fileURL, NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
    ]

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

    /// What `source`, a file or folder this process can open, is: its type and its kind, a folder's bytes estimated
    /// by `sizeOf`. Nil when it is a file whose type or size cannot be told.
    nonisolated private static func fileFacts(
        of source: URL, sizeOf: (@Sendable (URL) -> Int)?
    ) -> (type: TypeDescriptor, kind: ClipboardHeldFile.Kind)? {
        guard let values = try? source.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .fileSizeKey])
        else { return nil }
        if values.isDirectory == true {
            let type = TypeDescriptor(appleUTI: values.contentType?.identifier ?? UTType.folder.identifier)
            return (type, .folder(estimatedBytes: sizeOf?(source) ?? 0))
        }
        guard let contentType = values.contentType, let size = values.fileSize else { return nil }
        return (TypeDescriptor(appleUTI: contentType.identifier), .file(bytes: size))
    }

    /// A file a drop's promise produces, as the promise declares it.
    private struct PromisedFile: Sendable {
        let name: String
        let type: TypeDescriptor
        let isFolder: Bool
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
            name: name, type: TypeDescriptor(appleUTI: (contentType ?? fallbackType).identifier), isFolder: isFolder)
    }
}
